import { catalogReceipt } from "./fixtures/catalog-receipt.mjs";
import { existingOwnerReceipt, useProductFixture } from "./authenticated-product-fixture.mjs";
import test from "node:test";
import assert from "node:assert/strict";
import { createHash, randomUUID } from "node:crypto";
import { CURATED_DISCOVER_SOURCES, parseApplePodcastsTopEpisodesJson, parseRssOrAtomFeed, assessCatalogBatch, buildSectionItems, handleDiscoverFeed, handleDiscoverSectionPage, allocateDiscoverSourceCandidateBudgets, refreshDiscoverCatalog } from "../discover.ts";
import { runDailyReading, scheduleDailyReading, supplementalLimits } from "../daily-reading.ts";
import { DISCOVER_CATALOG_R2_KEY, discoverCatalogWitnessKey } from "../discover-metadata.ts";
import { PUBLISHED_READING_KEY, READING_TTL, readingKey, readingFilter, firstPartyArticle, readingDigest } from "../public-reading.ts";
import { handleWebExtract } from "../extract.ts";
import { canReadLink } from "../reading-catalog.ts";
import worker, { setClerkJwtVerifierForTests, setContainerFetchForTests } from "../index.ts";

const day = new Date().toISOString().slice(0,10);
const now = new Date().toISOString();
const base = "discover/acquisition/v1/" + day + "/";
const plans = "ops/firecrawl-recovery/v1/" + day + "/";
const marker = "discover/daily-run/v1/" + day + ".json";
const clock = (time="05:00") => new Date(day+"T"+time+":00Z");
const context = {waitUntil(){}};
const dailyReader = {Authorization:"Bearer fixture-read"};
function existingDailyReader(t) {
  useProductFixture(t,{token:"fixture-read",subject:"owner_fixture",backend:async request=>{
    const path=new URL(request.url).pathname;
    const headers={"X-ReaderPod-Discover-Policy":"completed-v3","X-ReaderPod-Discover-Completed-V3":"-"};
    if(path==="/v1/discover/feed") return Response.json({sections:[]},{headers});
    assert.equal(path,"/v1/discover/sections/top_picks");
    return new Response(null,{status:204,headers});
  }});
}
const site = "research-journal.example.org";
const article = (key, fields={}) => ({
  canonical_url:"https://"+site+"/articles/"+key,
  title:"The expansion of the universe and the work of observatories "+key,
  summary:"A study of the history of astronomy using independent observations of the night sky.",
  source_name:"Research Journal",source_domain:site,source_slug:"journal",
  daily_feed_key:readingDigest(JSON.stringify(["https://"+site+"/news.xml",site,"rss"])),
  topics:["science"],author_name:"Jamie Doe",author_slug:"jamie-doe",detected_language:"en",
  content_kind:"article", published_at:now,discovered_at:now,id:randomUUID(),source_id:randomUUID(),
  quality_weight:.8,reading_time_minutes:5,cover_image_url:null,word_count:0,
  ...fields,
});

function setupStore() {
  const store=new Map();
  let writes=0;
  return {store,
    async head(k){ return store.get(k)??null; },
    async get(k){ return store.get(k)??null; },
    async put(k,raw,o={}){
      const current=store.get(k);
      if (o.onlyIf?.etagMatches && o.onlyIf.etagMatches!==current?.etag) return null;
      if ((o.onlyIf?.etagDoesNotMatch==="*"||o.onlyIf?.get?.("if-none-match")==="*")&&current) return null;
      const entry={key:k,etag:String(++writes),uploaded:new Date(),customMetadata:o.customMetadata,
        json:async()=>JSON.parse(raw),text:async()=>raw};
      store.set(k,entry);return entry;
    },
    async list({prefix="",include,cursor="0"}={}){
      const start=Number(cursor),limit=3;
      const keys=[...store.keys()].filter(k=>k.startsWith(prefix)).sort();
      const objects=keys.slice(start,start+limit).map(key=>({key,uploaded:store.get(key).uploaded,
        customMetadata:include?.includes("customMetadata")?store.get(key).customMetadata:undefined}));
      return {objects,truncated:start+limit<keys.length,cursor:String(start+limit)};
    },
    async delete(key){for(const k of [key].flat())store.delete(k);},
  };
}

function html(free, count=22) {
  const ld=JSON.stringify({"@type":"Article",isAccessibleForFree:free,wordCount:500});
  const paragraphs=Array.from({length:count},(_,i)=>"<p>Observation "+i+" describes the relationship between science and art. During the Renaissance many people studied how light changed with distance, time and the seasons.</p>").join("");
  return '<html><head><title>Observatories</title><script type="application/ld+json">'+ld+'</script></head><body><article><h1>Observatories</h1>'+paragraphs+'</article></body></html>';
}

function mockClassifier(state) {
  const answers={};
  for (const [key,item] of Object.entries(state.articles)) {
    const noul=n=>({type:"noul",noul:n}),choice=c=>({type:"choice",choice:c});
    const values={content_format:choice("standalone_essay_or_report"),is_standalone_reading:noul(.9),
      is_promotional_dominant:noul(.05),is_seo_filler_or_repetitive:noul(.05),
      has_substantive_information:noul(.9),fits_canonical_topic:noul(.9),primary_topic:choice("science"),
      timeliness_type:choice("evergreen_deep"),substantive_depth_score:{type:"score",score:item.title.includes("low")?.6:2.6}};
    for(const [k,v] of Object.entries(values))answers[key+"_"+k]=v;
  }
  return {model:"jev-1.14.0", answers,usage:{input_tokens:1800,output_tokens:20}};
}

async function setup(t, paths=["free","render","marked","low","blocked"]) {
  const bucket=setupStore(), tasks=[], posts=[], calls=[], assessments=[], pages=[];
  const directory={domain:site,slug:"journal",name:"Research Journal",feed_url:"https://"+site+"/news.xml",
    is_active:true,is_withdrawn:false};
  const history={recent:[],priority:[],archive:[]};
  const env={
    DISCOVER_AUTOMATIC_READING:"true",DISCOVER_PUBLIC_READING:"true",FIRECRAWL_DAILY_ENABLED:"true",
    CF_ACCOUNT_ID:"test",CF_AIG_GATEWAY_ID:"offline",CF_AIG_FIRECRAWL_PROVIDER:"custom-firecrawl",CF_AIG_TOKEN:"test",
    FIRECRAWL_RECOVERY_DAILY_CAP:"100",FIRECRAWL_RECOVERY_HISTORY_CAP:"20",FIRECRAWL_RECOVERY_30D_CAP:"1500",
    FIRECRAWL_RECOVERY_ALIASES:"empty,second", WORKER_SHARED_SECRET:"example",BACKEND_ORIGIN:"https://backend.example",
    CONTENT_BUCKET:bucket,
    IMPORT_QUEUE:{
      send:async(body,opts)=>tasks.push({body,...opts}),
      sendBatch:async(batch)=>tasks.push(...batch),
    },
    AI:{run:async(_model,{state})=>{assessments.push(state);return mockClassifier(state);}},
  };
  const items=paths.map(s=>article(s));
  if(items.length)await assessCatalogBatch(env,items);
  const snapshot={version:1,generated_at:now,run_completed_at:now,daily_run_date:day,items,
    source_count:1,synced_sources:1,failed_sources:[],item_count:items.length};
  const save=()=>bucket.put(DISCOVER_CATALOG_R2_KEY,JSON.stringify(snapshot));
  await save();
  await bucket.put(marker,"{}");
  const f={env,bucket,history,tasks,posts,calls,pages,assessments,items,save,snapshot,directory,
    execute:(body,attempt=1)=>runDailyReading(env,body,attempt),
    read:async key=>(await bucket.get(key))?.json(),
    async drain(){
      let count=0;
      while(tasks.length){
        assert.ok(++count<1200);
        const {body}=tasks.shift();
        if(!["discover_acquire","discover_cycle","discover_publish","discover_author_feed"].includes(body.kind))continue;
        let ack=false;
        await worker.queue({messages:[{body,attempts:1,ack(){ack=true;},retry(){assert.fail("unexpected retry "+body.kind+" "+body.stage);}}]},env,context);
        assert.ok(ack);
      }
    },
    async start(){
      // This fixture isolates the Daily producer; scheduler fan-out is
      // covered separately with exact Inbox and legacy-trigger assertions.
      await scheduleDailyReading(env,clock());
      assert.equal(tasks[0]?.body.kind,"discover_cycle");
    },
  };
  t.mock.method(globalThis,"fetch",async(input,init)=>{
    const url=String(input);
    if(url==="https://backend.example/v1/discover/catalog/upsert-batch"){
      const data=JSON.parse(init.body);
      assert.equal(init.headers["X-Worker-Secret"],"example");
      assert.ok(data.sync_key.startsWith("jev-refresh:reading:"));
      assert.deepEqual(data.sources,[]);
      assert.ok(data.items.every(i=>i.jev_assessed && i.source_slug.startsWith("catalog-")));
      if(f.feedback)return f.feedback(data);
      return Response.json({ok:true,sync_key:data.sync_key,items_upserted:data.items.length,blocked_items:0,skipped_items:0});
    }
    if(url==="https://backend.example/v1/discover/catalog/author-feeds")return Response.json({feeds:f.channels});
    if(url==="https://backend.example/v1/discover/catalog/author-arrivals"){
      assert.equal(init.headers["X-Worker-Secret"],"example");
      return f.arrivals(JSON.parse(init.body));
    }
    if(f.channels?.some(feed=>feed.feed_url===url))return f.poll(url,init);
    if(url==="https://backend.example/v1/discover/catalog/source-directory?purpose=acquisition") {
      return Response.json({purpose:"acquisition",sources:f.unavailable?[]:f.directoryRows??[directory]});
    }
    if(url==="https://backend.example/v1/discover/catalog/source-directory" ||
      url==="https://backend.example/v1/discover/catalog/source-states") {
      return Response.json({sources:f.unavailable?[]:f.directoryRows??[directory]});
    }
    if(url==="https://backend.example/v1/discover/catalog/reading-candidates"){
      assert.equal(init.method,"POST");
      assert.equal(init.headers["X-Worker-Secret"],"example");
      assert.equal(init.redirect,"manual");
      const r=JSON.parse(init.body);
      pages.push(r);
      if(r.lane==="verify" && f.verifyTimeout)throw new DOMException("local proof timeout","TimeoutError");
      if(history[r.lane]===null || (r.lane==="verify" && f.verifyDown))return new Response(null,{status:503});
      const rows=r.lane==="verify"?Object.values(history).flat().filter(x=>x&&r.ids.includes(x.id)):history[r.lane];
      const next = {priority:f.cursor, recent:f.recentCursor};
      return Response.json({items:rows,scanned:rows.length,next_cursor:next[r.lane]||""});
    }
    if(url===directory.feed_url && f.feed) return f.feed(init);
    if(url.startsWith("https://"+site+"/") || url.startsWith("https://www."+site+"/") ||
      f.syntheticOrigins?.has(new URL(url).hostname)){
      assert.equal(init.credentials,"omit");
      calls.push(url);
      if(f.origin)return f.origin(url);
      if(url.endsWith("blocked"))return new Response(null,{status:403});
      const paid=/marked|low/.test(url),short=url.includes("render");
      return new Response(html(!paid,short?12:22),{headers:{"content-type":"text/html"}});
    }
    if(!url.startsWith("https://gateway.ai.cloudflare.com/v1/test/offline/custom-firecrawl/v2/"))throw Error("unexpected_origin");
    assert.equal(JSON.parse(init.headers["cf-aig-metadata"]).trigger,"system_public_recovery");
    if(init.method==="GET")return Response.json({success:true,data:{remainingCredits:init.headers["cf-aig-byok-alias"]==="empty"?0:123}});
    const req=JSON.parse(init.body);
    assert.equal(req.proxy,"basic");
    assert.equal(req.headers,undefined);
    posts.push(req.url);
    if(f.scrape)return f.scrape(req.url);
    return Response.json({success:true,data:{metadata:{sourceURL:req.url,url:req.url,statusCode:200},rawHtml:html(!req.url.includes("marked"))}});
  });
  return f;
}

test("the regular cron performs selection, free verification, paid recovery and actual serving",async t=>{
  const f=await setup(t);
  const older=article("history",{published_at:"2020-03-04T00:00:00Z"});
  f.history.recent.push(article("today"));
  f.history.priority.push(older);
  f.history.archive.push(article("render-older",{published_at:null}),article("free"));
  f.cursor=older.id;
  await f.start();
  await f.drain();
  const r=await f.read(base+"complete.json");
  assert.equal(r.selected,8);
  assert.equal(r.free.saved,3);
  assert.equal(r.free.http_403,1);
  assert.equal(r.free.declared_paid,2);
  assert.equal(r.qualified_gaps,3);
  assert.deepEqual(r.recovery,{saved:3});
  assert.equal(r.reserved,3);
  assert.equal(r.history_reserved,1);
  assert.equal((await f.read("discover/acquisition/v1/progress.json")).cursors.priority,older.id);
  assert.equal(f.posts.length,3);
  assert.ok(f.posts.at(-1).endsWith("/render-older"));
  const served=await f.read(PUBLISHED_READING_KEY);
  assert.deepEqual(served.items.map(x=>x.canonical_url.split("/").at(-1)).sort(),["blocked","free","history","render","render-older","today"]);
  assert.equal(served.items.find(x=>x.id===older.id).published_at,older.published_at);
  const rising=buildSectionItems("rising",served.items,{nowMs:Date.now(),preferredTopics:new Set(),profile:null});
  assert.ok(rising.every(x=>x.item.published_at===now));
  assert.equal(rising.length,4);
  const before=f.calls.length;
  const valid=await readingFilter(f.env);
  for(const row of [...served.items,...f.items]){
    const url=row.canonical_url;
    const expected=served.items.some(x=>x.canonical_url===url);
    assert.equal(valid(row),expected);
    const resp=await handleWebExtract(new Request("https://api.example/v1/extract",{method:"POST",body:JSON.stringify({url,context:"discover"})}),f.env);
    assert.equal(resp.status,expected?200:404);
    if(expected)assert.ok((await resp.json()).markdown_body);
  }
  await scheduleDailyReading(f.env,clock("05:15"));
  assert.equal(f.tasks.length,0);
  assert.equal(f.posts.length,3);
  assert.equal(before,f.calls.length);
});

const cycle = {kind:"discover_cycle", day};
const dayRoot = "discover/acquisition/v1/";
async function legacyAuthorityFixture(f) {
  // These historical transport fixtures intentionally predate ranking-only
  // membership. Current publisher policy has its own exact-slate fixtures.
  const {recommendations, ...release} = await f.read(PUBLISHED_READING_KEY);
  await f.bucket.put(PUBLISHED_READING_KEY, JSON.stringify(release));
  return release;
}
// Simulate the administrator's atomic change to the official edition.
async function withdraw(f, rows) {
  const current = await f.bucket.get(PUBLISHED_READING_KEY);
  const snapshot = await current.json();
  const withdrawn = new Set(snapshot.withdrawn_article_digests);
  for (const row of rows) withdrawn.add(readingDigest(row.canonical_url));
  const items = snapshot.items.filter(item => !withdrawn.has(readingDigest(item.canonical_url)));
  assert.ok(await f.bucket.put(PUBLISHED_READING_KEY, JSON.stringify({
    ...snapshot, items, item_count:items.length, withdrawn_article_digests:[...withdrawn],
  }), { onlyIf:{etagMatches:current.etag} }));
}
const aged = (n=1) => new Date(Date.now()-n*86400_000).toISOString();
const progressKey = dayRoot+"progress.json";

async function startFree(f) {
  await f.execute(cycle);
  const ready=f.tasks.splice(0);
  return ready.filter(x=>x.body.kind==="discover_acquire");
}
async function startPaid(f) {
  for(const task of await startFree(f))await f.execute(task.body);
  await f.execute(cycle);
  return f.tasks.splice(0).filter(x=>x.body.kind==="discover_acquire");
}

test("daily receipts survive replay, partial dispatch, a lost callback and untrusted job fields",async t=>{
  const f=await setup(t,["free","render","render-next"]);
  const queue=await startFree(f);
  assert.equal(queue.length,3);
  assert.ok(queue.every(x=>Object.keys(x.body).sort().join(",")==="day,digest,kind,stage"));
  assert.deepEqual(queue.map(x=>x.delaySeconds),[0,4,8]);
  const foreign={...queue[0].body,url:"https://unregistered.example/test",digest:"a".repeat(64)};
  await f.execute(foreign);
  await f.execute({...queue[0].body,stage:"recovery"});
  await f.execute({...queue[0].body,day:"2001-01-01"});
  await f.execute({...queue[0].body,stage:"bogus"});
  assert.deepEqual(f.calls,[]);
  await f.execute(queue[0].body);
  await f.execute(queue[0].body);
  await f.execute(cycle);
  assert.deepEqual(f.tasks.splice(0).map(t=>t.body.kind),["discover_publish"]);
  assert.equal(f.calls.length,1);
  const watchdog=f.bucket.store.get(base+"claims/dispatch-free");
  watchdog.uploaded=new Date(aged(1));
  await scheduleDailyReading(f.env,clock("05:15"));
  await f.execute(f.tasks.shift().body);
  assert.equal(f.tasks.filter(x=>x.body.kind==="discover_acquire").length,2);
  await f.drain();
  assert.equal(f.posts.length,2);
  assert.equal((await f.read(base+"complete.json")).published.articles,3);
  await f.execute(cycle);
  await f.execute({...queue[1].body,stage:"recovery"});
  assert.equal(f.posts.length,2);
  assert.equal(f.tasks.length,0);
});

test("free articles release even before slow recovery finishes, a withdrawal revokes both stages",async t=>{
  const f=await setup(t,["free","render"]);
  const jobs=await startPaid(f);
  assert.equal(jobs.length,1);
  assert.equal((await f.read(PUBLISHED_READING_KEY)).items.length,1);
  assert.equal(await f.read(base+"complete.json"),undefined);
  f.directory.is_withdrawn=true;
  await withdraw(f,[f.items[0]]);
  await f.execute(jobs[0].body);
  await f.execute(cycle);
  assert.equal(f.posts.length,0);
  assert.equal((await f.read(PUBLISHED_READING_KEY)).items.length,0);
  assert.equal((await f.read(base+"complete.json")).recovery.eligibility_changed,1);
});

test("an approved history item removed during rendering cannot be cached or displayed",async t=>{
  const f=await setup(t,["free"]);
  const old=article("render", {published_at:aged(25)});
  f.history.archive.push(old);
  f.scrape=url=>{
    f.history.archive=[];
    return Response.json({success:true,data:{rawHtml:html(true),metadata:{statusCode:200,url,sourceURL:url}}});
  };
  await f.start(); await f.drain();
  const result=await f.read(base+"complete.json");
  assert.equal(result.reserved,1);
  assert.equal(result.recovery.changed,1);
  assert.equal(result.published.articles,1);
  assert.equal(await f.read(readingKey(old.canonical_url)),undefined);
});

test("no stale, revoked, unclassified or suppressed evidence can fund or publish an article",async t=>{
  const f=await setup(t,["render-a","render-b","render-c","render-d","free"]);
  f.items[0].title="Replaced public metadata";
  f.items[1].jev_assessed_at=aged(8);
  f.items[2].jev_assessed=false;
  f.items[3].jev_triage_action="suppress_from_discover";
  f.items[4].jev_answers=null;
  await f.save(); await f.start(); await f.drain();
  assert.deepEqual(f.posts,[]);
  assert.equal((await f.read(PUBLISHED_READING_KEY)).items.length,0);
  assert.deepEqual(f.calls,[]);
  assert.equal((await f.read(base+"complete.json")).free.editorial_skip,4);
});

test("the weekly cooldown and capped backlog are distinct and retain fresh priority over old feed entries",async t=>{
  const f=await setup(t,["render-older","render-today","render-yesterday","render-cooling"]);
  f.env.FIRECRAWL_RECOVERY_DAILY_CAP="2";
  f.env.FIRECRAWL_RECOVERY_HISTORY_CAP="1";
  f.items[0].published_at=aged(10);
  f.history.archive.push(article("render-archive",{published_at:null}));
  await f.save();
  await f.bucket.put("ops/firecrawl-recovery/v1/recent/"+readingDigest(f.items[3].canonical_url),"{}");
  await f.start(); await f.drain();
  const r=await f.read(base+"complete.json");
  assert.equal(r.qualified_gaps,5);
  assert.equal(r.cooling,1);
  assert.equal(r.reserved,2);
  assert.equal(r.history_reserved,0);
  assert.equal(r.deferred,2);
  assert.deepEqual(f.posts.sort(),f.items.slice(1,3).map(x=>x.canonical_url));
  assert.ok((await f.read(progressKey)).deferred.every(x=>x.carried_from));
});

test("an eligible old deferred article is reconsidered once, expired and duplicate records are ignored",async t=>{
  const f=await setup(t,["render-carry","render-old","free"]);
  const [carry,expired,free]=f.items;
  f.snapshot.items=[free];
  await f.save();
  await f.bucket.put(progressKey,JSON.stringify({day:aged().slice(0,10),cursors:{recent:"",priority:"",archive:""},
    deferred:[{...carry,carried_from:aged()},{...expired,carried_from:aged(8)},{...free,carried_from:aged()}]}));
  await f.start(); await f.drain();
  assert.equal((await f.read(base+"complete.json")).selected,2);
  assert.deepEqual(f.posts,[carry.canonical_url]);
  assert.deepEqual((await f.read(progressKey)).deferred,[]);
});

test("a daily cap includes history even for old stories still carried in the feed",async t=>{
  const f=await setup(t,["render-1","render-2","render-new"]);
  f.items[0].published_at=aged(8);
  f.items[1].published_at=aged(18);
  f.env.FIRECRAWL_RECOVERY_HISTORY_CAP="1";
  await f.save(); await f.start(); await f.drain();
  const r=await f.read(base+"complete.json");
  assert.equal(r.deferred,1);
  assert.equal(r.reserved,2);
  assert.equal(r.history_reserved,1);
  assert.ok(f.posts[0].endsWith("render-new"));
  assert.equal(r.published.archive_articles,1);
});

test("a rate-limited or ambiguous POST consumes at most one slot even if its receipt is lost",async t=>{
  const f=await setup(t,["render"]);
  f.scrape=()=>new Response("slow down",{status:429});
  const [{body}]=await startPaid(f);
  await f.execute(body);
  assert.equal((await f.read(base+"recovery/"+body.digest)).result,"provider_failed");
  await f.bucket.delete(base+"recovery/"+body.digest);
  f.bucket.store.get(base+"claims/recovery-"+body.digest).uploaded=new Date(aged());
  await f.execute(body,2);
  await f.execute(cycle);
  assert.equal(f.posts.length,1);
  assert.equal((await f.read(plans+"reservations.json")).length,1);
  assert.equal((await f.read(base+"complete.json")).published.articles,0);
});

test("the paid switch and the global kill switch independently preserve free delivery and pending gaps",async t=>{
  for (const [free, pending] of [[1, 1], [3, 2], [7, 1]]) {
    for (const overrides of [{FIRECRAWL_DAILY_ENABLED:"false"}, {COST_KILL_SWITCH:"true"},
      {FIRECRAWL_DAILY_ENABLED:"false", COST_KILL_SWITCH:"true"}]) {
      await t.test(JSON.stringify({free,pending,...overrides}), async context=>{
        const available = Array.from({length:free}, (_, i) => "free-" + i);
        const gaps = Array.from({length:pending}, (_, i) => "render-" + i);
        const f=await setup(context, [...gaps,...available]);
        Object.assign(f.env,overrides);
        await f.start();await f.drain();
        const r=await f.read(base+"complete.json");
        assert.equal(f.posts.length,0);
        assert.equal(r.published.articles,free);
        assert.equal(r.deferred,pending);
        const pool = await f.read(PUBLISHED_READING_KEY);
        assert.deepEqual(pool.items.map(item => item.canonical_url.split("/").at(-1)).sort(), available);
      });
    }
  }
});

test("recent review starts at the head each day while both historical scans resume",async t=>{
  const f=await setup(t,["free"]);
  const previous={recent:randomUUID(),priority:randomUUID(),archive:randomUUID()};
  await f.bucket.put(progressKey,JSON.stringify({day:aged().slice(0,10),cursors:previous,deferred:[]}));
  f.history.recent.push(article("arrival"));
  await f.start();await f.drain();
  const scans=f.pages.filter(p=>p.lane!=="verify").map(p=>[p.lane,p.cursor]);
  assert.deepEqual(scans,[["recent",""],["priority",previous.priority],["archive",previous.archive]]);
  assert.deepEqual((await f.read(progressKey)).cursors,{priority:"",archive:""});
  assert.equal((await f.read(base+"complete.json")).recent_author,1);
  assert.ok((await f.read(PUBLISHED_READING_KEY)).items.some(i=>i.id===f.history.recent[0].id));
});

for (const [scenario, count, limited, last, expect, age=1] of [
  ["unanimous",5,false,"http_403",true], ["small sample",4,false,"http_403",false],
  ["one success",6,false,"saved",false], ["missing receipt",6,false,null,false],
  ["renewal",1,true,"http_403",true], ["restored",1,true,"cached",false],
  ["rate limit",1,true,"http_429",false], ["yesterday missing",5,true,"http_403",false,2],
  ["no recent work",5,false,"other-lane",false], ["duplicate",5,false,"same-url",false],
  ["list offline",5,false,"outage",false],
]) test("prior article refusal does not ration sibling metadata: "+scenario,async t=>{
  const f=await setup(t,["free"]);
  const priorDay=aged(age).slice(0,10), prior=dayRoot+priorDay+"/";
  const items=[];
  for(let i=0;i<count;i++){
    const url=last==="same-url"?"https://"+site+"/duplicate":
      "https://"+(i%2?"www.":"")+site+"/stories/"+i;
    items.push(article(i,{canonical_url:url,acquisition_lane:last==="other-lane"?"archive":"recent"}));
    const outcome=i===count-1&&last!=="same-url"&&last!=="other-lane"?last:"http_403";
    if(outcome)await f.bucket.put(prior+"free/"+readingDigest(url),"{}",{customMetadata:{outcome}});
  }
  if(last==="outage"){
    const orig=f.bucket.list.bind(f.bucket);
    f.bucket.list=opts=>opts.prefix===prior+"free/"?Promise.reject(Error("unavailable")):orig(opts);
  }
  await f.bucket.put(progressKey,JSON.stringify({day:priorDay,cursors:{priority:"",archive:""},deferred:[]}));
  await f.bucket.put(prior+"selection.json",JSON.stringify({day:priorDay,items,
    recent_limited_origins:limited?[site]:undefined}));
  f.history.recent.push(article("arrival"),article("another-arrival"));
  await f.start();
  await f.drain();
  assert.ok(f.pages.every(p=>!("limited_domains" in p)));
  const selection=await f.read(base+"selection.json");
  assert.ok(selection.items.some(i=>i.canonical_url.endsWith("/arrival")));
  assert.ok(selection.items.some(i=>i.canonical_url.endsWith("/another-arrival")));
  assert.equal(selection.recent_limited_origins,undefined);
  assert.equal(f.posts.length,0);
});

test("a stale backend continuation for recent arrivals cannot be committed",async t=>{
  const f=await setup(t,["free"]);
  f.history.recent.push(article("late"));
  f.recentCursor=randomUUID();
  await f.start();await f.drain();
  const report=await f.read(base+"complete.json");
  assert.deepEqual(report.unavailable,["recent"]);
  assert.equal(report.published.articles,1);
  assert.deepEqual((await f.read(progressKey)).cursors,{priority:"",archive:""});
});

test("Rising needs a recent publication date even for legacy cards, podcasts and rediscoveries",async t=>{
  const f=await setup(t,["past","undated","fresh","future"]);
  const dates=[aged(8),null,aged(2),aged(-2)];
  for(const [index,item] of f.items.entries()){
    item.canonical_url="https://worksinprogress.co/issue/story-"+index;
    item.published_at=dates[index];
    await f.bucket.put(readingKey(item.canonical_url),"{}");
  }
  const chart = chartFixture();
  f.directoryRows = [f.directory, chart.directory];
  f.items.push({...chart.episodes[0],published_at:aged(11)});
  await f.save();
  const readFeed=async()=> (await handleDiscoverFeed(new Request("https://api.example/v1/discover/feed"),f.env,context)).json();
  // Raw collection rows are not a public feed before a canonical publication.
  const beforePublication=await handleDiscoverFeed(new Request("https://api.example/v1/discover/feed"),f.env,context);
  assert.equal(beforePublication.status,503);
  assert.equal((await beforePublication.json()).code,"discover_selection_unavailable");
  await f.bucket.put(PUBLISHED_READING_KEY,JSON.stringify({
    ...f.snapshot,items:f.items,item_count:5,automated:true,podcast_sources_checked:true,
  }));
  const feed=await readFeed();
  assert.equal(feed.item_count,5);
  assert.equal(feed.podcast_item_count,1);
  // A fresh article used by a previous preview must not be duplicated. Check
  // the actual dedicated Rising endpoint for temporal membership instead.
  const visible=feed.sections.flatMap(s=>s.cards.map(c=>c.canonical_url));
  assert.equal(visible.filter(url=>url===f.items[2].canonical_url).length,1);
  const rising=await (await handleDiscoverSectionPage(
    new Request("https://api.example/v1/discover/sections/rising"),"rising",f.env,context
  )).json();
  assert.deepEqual(rising.cards.map(c=>c.canonical_url),[f.items[2].canonical_url]);
  const instant=Date.parse(now);
  const cut=new Date(instant-7*86400_000).toISOString();
  const entries=buildSectionItems("rising",[
    article("exact",{published_at:cut}),article("unknown",{published_at:null,acquisition_lane:"daily"}),
    article("historical",{acquisition_lane:"priority"}),article("current",{acquisition_lane:"recent"}),
  ].map(item => ({
    ...item, jev_assessed: true, jev_triage_action: "pass", jev_assessed_at: now,
    jev_content_format: "standalone_essay_or_report",
  })),{nowMs:instant,preferredTopics:new Set(),profile:null});
  assert.deepEqual(entries.map(e=>e.item.acquisition_lane),["recent"]);
});

test("a partial inventory outage preserves its cursor and other lanes continue independently",async t=>{
  const f=await setup(t,["free"]);
  const cursor=randomUUID();
  await f.bucket.put(progressKey,JSON.stringify({day:aged(1).slice(0,10),cursors:{recent:"",archive:"",priority:cursor},deferred:[]}));
  f.history.archive.push(article("archive",{published_at:aged(16)}));
  f.history.priority=null;
  await f.start();await f.drain();
  const r=await f.read(base+"complete.json");
  assert.deepEqual(r.unavailable,["priority"]);
  assert.equal((await f.read(progressKey)).cursors.priority,cursor);
  assert.equal(r.published.archive_articles,1);
  assert.equal(r.published.articles,2);
});

test("source directory failure is retryable, never reported as an empty successful publication",async t=>{
  const f=await setup(t,["free"]);
  f.unavailable=true;
  await assert.rejects(()=>f.execute(cycle),/reading_sources_unavailable/);
  assert.equal(await f.read(base+"complete.json"),undefined);
  assert.equal(await f.read(progressKey),undefined);
  f.unavailable=false;
  f.bucket.store.get(base+"claims/select").uploaded=new Date(aged());
  await f.start(); await f.drain();
  assert.equal((await f.read(base+"complete.json")).published.articles,1);
});

test("withdrawal checks cannot backdate, renew or keep serving withdrawn public proofs",async t=>{
  const f=await setup(t,["free"]);
  await f.start();await f.drain();
  const approved=await readingFilter(f.env);
  assert.equal(approved(f.items[0]),true);
  const entry=f.bucket.store.get(readingKey(f.items[0].canonical_url));
  const etag=entry.etag;
  f.directory.is_active=false;
  f.directory.is_withdrawn=true;
  await scheduleDailyReading(f.env,clock("06:00"));
  assert.equal((await readingFilter(f.env))(f.items[0]),true);
  await withdraw(f,f.items);
  assert.equal((await readingFilter(f.env))(f.items[0]),false);
  assert.equal(entry.etag,etag);
  assert.equal(f.calls.length,1);
  assert.deepEqual(f.posts,[]);
  assert.equal(f.tasks.length,0);
});

test("old private receipts expire independently of public bodies, budget and summary records",async t=>{
  const f=await setup(t,["free"]);
  const old=dayRoot+aged(8).slice(0,10)+"/";
  const stale=readingKey("https://other.example/path");
  for(const k of [stale,old+"free/key",old+"selection.json",old+"complete.json",plans+"reservations.json"]){
    await f.bucket.put(k,k.endsWith("reservations.json")?"[]":"{}");
    f.bucket.store.get(k).uploaded=new Date(aged(8));
  }
  await f.start();await f.drain();
  for(const k of [old+"free/key",old+"selection.json"])assert.equal(await f.read(k),undefined);
  assert.deepEqual(await f.read(stale),{}, "no public body sweep");
  assert.deepEqual(await f.read(old+"complete.json"),{});
  assert.deepEqual(await f.read(plans+"reservations.json"),[]);
  const current=f.bucket.store.get(readingKey(f.items[0].canonical_url));
  current.uploaded=new Date(aged(2));
  assert.equal((await readingFilter(f.env))(f.items[0]),true);
});

test("neither a fake external URL nor an RSS-only publication can enter the general recovery workflow",async t=>{
  const f=await setup(t,["render"]);
  for(const url of ["https://test.substack.com/p/x","https://substack.com/p/y","https://localhost/a",
    "https://127.0.0.1/x","https://"+site+"/login/private","https://"+site+"/page?token=secret",
    "https://"+site+"/post#preview","https://"+site+"/post.pdf","https://"+site+"/%61pi/path",
    "https://user@"+site+"/story","https://"+site+":8888/story"]){
    assert.equal(firstPartyArticle(url,new URL(url).hostname),false,url);
  }
  assert.equal(canReadLink(article("free",{source_domain:"another.example.org"}),f.env),false);
  f.directory.source_category="substack";
  await f.start(); await f.drain();
  assert.equal((await f.read(base+"complete.json")).selected,0);
  assert.deepEqual(f.posts,[]);
  assert.deepEqual(f.calls,[]);
});

test("Jev supplemental work scales down to protect daily intake and handles leap months",()=>{
  const count=q=>Object.values(q).reduce((a,b)=>a+b,0);
  assert.deepEqual(supplementalLimits(day,5),{recent:150,priority:60,archive:90});
  assert.equal(count(supplementalLimits(day,-0.01)),0);
  assert.equal(count(supplementalLimits(day,0)),0);
  assert.ok(count(supplementalLimits("2028-02-29",.02))>count(supplementalLimits("2028-02-28",.02)));
  assert.ok(count(supplementalLimits("2028-02-01",.3))<count(supplementalLimits("2027-02-01",.3)));
});

test("oversubscribed metadata floors rotate without exceeding the candidate ceiling",()=>{
  const sources=[{slug:"rank",adapter:"xworkmind_ranking",dailyCandidateBudget:100},
    ...Array.from({length:800},(_,i)=>({slug:"publication-"+i,dailyCandidateBudget:5}))];
  const one=allocateDiscoverSourceCandidateBudgets(sources,700);
  const next=allocateDiscoverSourceCandidateBudgets(sources,700,600);
  assert.equal(one.get("rank"),100);
  assert.equal([...one.values()].reduce((a,b)=>a+b),700);
  assert.ok(sources.every(s=>one.get(s.slug)||next.get(s.slug)));
});


function rssFixture(f) {
  const entries=["free","render"].map(name=>{
    const x=article(name);
    return "<item><title>"+x.title+"</title><link>"+x.canonical_url+"</link><description>"+x.summary+
      "</description><pubDate>"+new Date(now).toUTCString()+"</pubDate></item>";
  }).join("");
  let runs=0;
  f.feed=()=>{
    runs++;
    return new Response('<?xml version="1.0"?><rss version="2.0"><channel><title>Research journal</title>'+
      entries+"</channel></rss>",{headers:{"content-type":"application/rss+xml",etag:"first"}});
  };
  f.directory.adapter="rss";
  f.directory.topics=["science"];
  f.directory.kind="publisher";
  f.directory.daily_candidate_budget=10;
  return ()=>runs;
}

test("a revised feed title cannot borrow the old excerpt while an unchanged entry retains it", async t=>{
  const f=await setup(t,["free","render"]);
  await f.bucket.delete([marker]);
  rssFixture(f);
  const original=f.feed;
  f.feed=async()=>new Response((await original().text()).replaceAll(/<description>.*?<\/description>/g,"")
    .replace(f.items[0].title,"A correction on a different scientific measurement"));
  await scheduleDailyReading(f.env,clock());
  const {items}=await f.read(DISCOVER_CATALOG_R2_KEY);
  const byUrl=i=>items.find(x=>x.canonical_url===f.items[i].canonical_url);
  assert.equal(byUrl(0).summary||"","");
  assert.notEqual(byUrl(0).jev_evidence_hash,f.items[0].jev_evidence_hash);
  assert.equal(byUrl(1).summary,f.items[1].summary);
  assert.equal(byUrl(1).jev_evidence_hash,f.items[1].jev_evidence_hash);
});

for (const [label, generator, deny] of [
  ["channel","Substack",true], ["lookalike","NotSubstack",false],
]) test("RSS-only follows verified platform evidence, including prior and history items: "+label,async t=>{
  const f=await setup(t,[]);
  await f.bucket.delete([marker,DISCOVER_CATALOG_R2_KEY]);
  rssFixture(f);
  const original=f.feed;
  f.feed=async()=>new Response((await original().text()).replace("<channel>","<channel><generator>"+
    generator+"</generator>").replace("<description>","<description>Substack newsletter hosted by "));
  f.history.priority.push(article("old-story",{published_at:aged(9)}));
  await scheduleDailyReading(f.env,clock());
  await f.drain();
  assert.equal((await f.read(DISCOVER_CATALOG_R2_KEY)).items.length,2);
  const report=await f.read(base+"complete.json");
  if(deny){
    assert.equal(report.selected,0);
    assert.deepEqual(f.calls,[]);
    assert.deepEqual(f.posts,[]);
    assert.equal(report.published.articles,0);
    assert.equal(f.pages.filter(p=>p.lane==="priority").length,1);
  }else{
    assert.equal(report.selected,3);
    assert.equal(report.published.articles,3);
    assert.equal(f.posts.length,1);
  }
});

test("newly identified custom domains revoke an old publication and a queued paid job",async t=>{
  const f=await setup(t,["free","render"]);
  const [{body}]=await startPaid(f);
  assert.equal((await readingFilter(f.env))(f.items[0]),true);
  await f.bucket.put("discover/rss-only/v1.json",JSON.stringify([site]));
  assert.equal((await readingFilter(f.env))(f.items[0]),false);
  await f.execute(body);
  await f.execute(cycle);
  assert.deepEqual(f.posts,[]);
  assert.equal((await f.read(base+"complete.json")).published.articles,1);
  assert.equal((await readingFilter(f.env))(f.items[0]),false,"RSS-only restrictions still prevent public access");
  assert.equal(firstPartyArticle("https://www.asimov.press/p/today","asimov.press"),false);
  assert.equal(firstPartyArticle("https://journal.example/p/today","journal.example"),true);
});

test("scheduled covers are planned from the new Jev decisions and keep the raw intake intact",async t=>{
  const f=await setup(t,[]);
  rssFixture(f);
  const prior=f.env.AI.run;
  f.env.AI.run=async (...args)=>{
    const response=await prior(...args);
    for(const [key,a] of Object.entries(response.answers)){
      if(key.endsWith("_content_format")){
        a.choice="podcast_episode";
        break;
      }
    }
    return response;
  };
  const result=await refreshDiscoverCatalog(f.env,undefined,undefined,{dailyRunDate:day,enrichCovers:true,force:true});
  assert.equal(result.items.length,2);
  const pending=f.tasks.filter(t=>t.body.kind==="discover_metadata_enrich").flatMap(t=>t.body.items);
  assert.equal(pending.length,1);
  assert.equal(pending[0].canonical_url,result.items.find(i=>i.jev_content_format==="standalone_essay_or_report").canonical_url);
});

test("oversized publisher XML never sends the partial entry to Jev or recovery",async t=>{
  const f=await setup(t,[]);
  await f.bucket.delete([marker,DISCOVER_CATALOG_R2_KEY]);
  const runs=rssFixture(f);
  const source=f.feed;
  f.feed=async()=>{
    const body=await source().text();
    const split=body.indexOf("<description>",body.indexOf("</item>"))+"<description>".length;
    return new Response(body.slice(0,split)+"文".repeat(1_400_000)+body.slice(split),{
      headers:{etag:'"clipped-must-not-advance"'},
    });
  };
  await scheduleDailyReading(f.env,clock());
  await f.drain();
  assert.equal(runs(),1);
  const receipt=await f.read(marker);
  assert.equal(receipt.item_count,1);
  assert.ok(Object.values(receipt.source_failures).includes("partial_feed"));
  assert.ok(Object.values(await f.read("discover/source-state/v1.json")).every(state=>!state.etag&&!state.captureCoverage));
  assert.equal((await f.read(base+"complete.json")).published.articles,1);
  assert.deepEqual(f.calls,[article("free").canonical_url]);
  assert.deepEqual(f.posts,[]);
});

test("scheduled collection cannot bootstrap the official edition from the retired raw snapshot",async t=>{
  const f=await setup(t,[]);
  const legacyEpisode=chartFixture().episodes[0];
  await f.bucket.put(DISCOVER_CATALOG_R2_KEY,JSON.stringify({
    ...f.snapshot,item_count:1,items:[legacyEpisode],
  }));
  await f.bucket.delete(marker);
  const runs=rssFixture(f);
  await scheduleDailyReading(f.env,clock());
  assert.equal(runs(),1);
  assert.equal(await f.read(PUBLISHED_READING_KEY),undefined);
  assert.ok(f.tasks.some(task=>task.body.kind==="discover_cycle"));
  await f.drain();
  const edition=await f.read(PUBLISHED_READING_KEY);
  assert.equal(edition.automated,true);
  for (const name of ["free","render"]) {
    assert.ok(edition.items.some(item=>item.canonical_url===article(name).canonical_url));
  }
  assert.ok(!edition.items.some(item=>item.canonical_url===legacyEpisode.canonical_url));
  assert.ok(Array.isArray(edition.recommendations.keys));
});

test("overlapping scheduled deliveries collect one real RSS feed, approve it, and serve refresh without new spend",async t=>{
  const f=await setup(t,[]);
  await f.bucket.delete([marker,DISCOVER_CATALOG_R2_KEY]);
  const runs=rssFixture(f);
  await scheduleDailyReading(f.env,clock("04:45"));
  assert.equal(runs(),0);
  await Promise.all([scheduleDailyReading(f.env,clock()),scheduleDailyReading(f.env,clock())]);
  assert.equal(runs(),1);
  assert.equal((await f.read(marker)).item_count,2);
  assert.equal(f.assessments.length,1);
  assert.equal(f.tasks.some(x=>x.body.kind==="discover_reading"),false);
  assert.equal(f.tasks.filter(x=>x.body.kind==="discover_catalog_pg_sync").length,1);
  await f.drain();
  assert.equal(f.posts.length,1);
  assert.equal((await f.read(base+"complete.json")).published.articles,2);
  for(const param of ["","refresh=1","refresh=catalog","force_sync=true"]){
    const response=await handleDiscoverFeed(new Request("https://api.example/v1/discover/feed?"+param), f.env, context);
    const feed=await response.json();
    assert.equal(feed.item_count,2);
    assert.equal(response.headers.get("cache-control"),"no-store");
    assert.equal(feed.sections.flatMap(s=>s.cards).length,0); // Two co-publisher stories cannot fill a 5% slate.
  }
  assert.equal(runs(),1);
  assert.equal(f.posts.length,1);
  assert.equal(f.assessments.length,1);
  assert.equal(f.tasks.length,0);
});

test("a missing catalog is repaired even if an old completion marker survived",async t=>{
  const f=await setup(t,[]);
  await f.bucket.delete(DISCOVER_CATALOG_R2_KEY);
  const runs=rssFixture(f);
  await scheduleDailyReading(f.env,clock("07:15"));
  await f.drain();
  assert.equal(runs(),1);
  assert.equal((await f.read(base+"complete.json")).published.articles,2);
});

test("transient failure retries only free verification, and no request is spent on HTTP denial",async t=>{
  const f=await setup(t,["render"]);
  f.origin=()=>new Response(null,{status:503});
  const [{body}]=await startFree(f);
  await assert.rejects(()=>f.execute(body),/transient_origin/);
  await assert.rejects(()=>f.execute(body,2),/transient_origin/);
  await f.execute(body,3);
  await f.execute(cycle);
  const r=await f.read(base+"complete.json");
  assert.equal(r.free.http_503,1);
  assert.equal(r.qualified_gaps,0);
  assert.equal(f.calls.length,3);
  assert.equal(f.posts.length,0);
});

test("a provisional corrupt body cannot authorize a restricted article or a paid attempt",async t=>{
  const f=await setup(t,["marked"]);
  const url=f.items[0].canonical_url;
  await f.bucket.put(readingKey(url),"{}");
  f.bucket.store.get(readingKey(url)).uploaded=new Date(aged());
  await startPaid(f);
  assert.equal((await readingFilter(f.env))(f.items[0]),false);
  assert.deepEqual(await f.read(readingKey(url)),{},"invalid bytes are never published or guessed to be a rejection");
  assert.equal(f.posts.length,0);
});

test("a changed title after selection blocks the paid operation without invalidating unrelated cover edits",async t=>{
  const f=await setup(t,["render-a","render-b"]);
  const jobs=await startPaid(f);
  f.items[0].title="This is no longer the original article";
  f.items[1].cover_image_url="https://"+site+"/cover.jpg";
  await f.save();
  for(const job of jobs)await f.execute(job.body);
  await f.execute(cycle);
  assert.deepEqual(f.posts,[f.items[1].canonical_url]);
  const ready=await f.read(PUBLISHED_READING_KEY);
  assert.equal(ready.items.length,1);
  assert.equal(ready.items[0].jev_answers,undefined);
});

test("Jev exhaustion never advances a backlog cursor or allows unclassified paid recovery",async t=>{
  const f=await setup(t,["free"]);
  f.history.priority.push(article("render-old",{published_at:aged(20)}));
  f.env.JEV_MONTHLY_BUDGET_USD="0";
  const prior=randomUUID();
  await f.bucket.put(progressKey,JSON.stringify({day:aged(1).slice(0,10),
    cursors:{recent:"",priority:prior,archive:""},deferred:[]}));
  await f.start();await f.drain();
  assert.equal((await f.read(progressKey)).cursors.priority,prior);
  const r=await f.read(base+"complete.json");
  assert.equal(r.jev_error,"budget_reserved_for_fresh");
  assert.equal(r.published.articles,1);
  assert.equal(f.pages.length,0);
  assert.deepEqual(f.posts,[]);
});


test("today's shorter origin never republishes yesterday's incomplete or corrupt proof as a fresh hit",async t=>{
  const f=await setup(t,["render","render-other"]);
  for(const [i,item] of f.items.entries()){
    const key=readingKey(item.canonical_url);
    const old=i===0?"invalid":JSON.stringify({canonical_url:item.canonical_url,access_state:"public_full",
      markdown_body:"stale",quality_signals:{word_count:220},blocks:Array(3).fill({plain_text:"old ".repeat(50)})});
    await f.bucket.put(key,old);
    f.bucket.store.get(key).uploaded=new Date(aged());
  }
  await f.start(); await f.drain();
  const r=await f.read(base+"complete.json");
  assert.equal(r.recovery.saved,2);
  assert.equal(r.recovery.cached,undefined);
  assert.equal(f.posts.length,2);
  for(const item of f.items)assert.ok((await f.read(readingKey(item.canonical_url))).quality_signals.word_count>=425);
});

test("simultaneous duplicate jobs cannot finalize a pending charge as a cooldown",async t=>{
  const f=await setup(t,["render"]);
  const [{body}]=await startPaid(f);
  let release,notify;
  const blocked=new Promise(resolve=>{release=resolve;});
  const entered=new Promise(resolve=>{notify=resolve;});
  f.scrape=async url=>{
    notify();
    await blocked;
    return Response.json({success:true,data:{metadata:{url,sourceURL:url,statusCode:200},rawHtml:html(true)}});
  };
  const work=f.execute(body);
  await entered;
  await f.execute(body);
  assert.equal(await f.read(base+"recovery/"+body.digest),undefined);
  release();
  await work;await f.execute(cycle);
  assert.equal((await f.read(base+"complete.json")).published.articles,1);
  assert.equal(f.posts.length,1);
});

test("downranked and non-article decisions never request a body or authorize a paid fallback",async t=>{
  const f=await setup(t,["render-a","render-b","render-c","free"]);
  f.items[0].jev_triage_action="downrank";
  f.items[1].jev_triage_action="uncertain";
  f.items[2].jev_content_format="podcast_episode";
  await f.save();
  await f.start();await f.drain();
  const r=await f.read(base+"complete.json");
  assert.equal(r.selected,4);
  assert.deepEqual(r.free,{editorial_skip:3,saved:1});
  assert.equal(r.published.articles,1);
  assert.deepEqual(f.calls,[article("free").canonical_url]);
  assert.deepEqual(f.posts,[]);
});

test("a revoked editorial decision stops spend when the article title is unchanged",async t=>{
  const f=await setup(t,["render"]);
  const [{body}]=await startPaid(f);
  f.items[0].jev_triage_action="downrank";
  f.items[0].jev_composite_score=.31;
  await f.save();
  await f.execute(body);await f.execute(cycle);
  assert.equal(f.posts.length,0);
  assert.equal((await f.read(base+"complete.json")).published.articles,0);
});

test("a broken paid ledger cannot authorize spend or block free releases",async t=>{
  const f=await setup(t,["render","free"]);
  await f.bucket.put(plans+"reservations.json","[false]");
  await f.start(); await f.drain();
  const r=await f.read(base+"complete.json");
  assert.equal(f.posts.length,0);
  assert.equal(r.reserved,null);
  assert.equal(r.allowance_status,"unavailable");
  assert.equal(r.deferred,1);
  assert.equal(r.published.articles,1);
});

test("catalog verification outages publish only independent media and replay verification before committing progress",async t=>{
  const f=await setup(t,["free"]);
  f.history.priority.push(article("older",{published_at:aged(20)}));
  for(const task of await startFree(f))await f.execute(task.body);
  f.verifyDown=true;
  await assert.rejects(()=>f.execute(cycle),/catalog_verification_unavailable/);
  assert.equal((await f.read(PUBLISHED_READING_KEY)).items.length,1);
  assert.equal(await f.read(progressKey),undefined);
  assert.equal(await f.read(base+"complete.json"),undefined);
  f.verifyDown=false;
  f.bucket.store.get(base+"claims/publish").uploaded=new Date(aged());
  await f.execute(cycle);
  assert.equal((await f.read(base+"complete.json")).published.articles,2);
  assert.equal(f.calls.length,2);
});

test("no false completion or partial release during a classifier-wide outage",async t=>{
  const f=await setup(t,["free"]);
  f.snapshot.jev_last_error="offline";
  f.items[0].jev_assessed=false;
  f.snapshot.collection_only=true;
  await f.save();
  await assert.rejects(()=>f.execute(cycle),/daily_classifier_unavailable/);
  assert.equal(await f.read(base+"complete.json"),undefined);
  assert.equal(await f.read(PUBLISHED_READING_KEY),undefined);
  assert.equal((await readingFilter(f.env))(f.items[0]),false);
});

function channel(host=site, fields={}) {
  return {author_id:randomUUID(),source_id:randomUUID(),feed_url:"https://"+host+"/feed",
    source_domain:host,author_name:"Jamie Doe",requires_byline:true,is_substack:false,...fields};
}
function incoming(host=site) {
  const feedItem=(key,pub,link="https://"+host+"/p/"+key,byline="Jamie Doe")=>
    "<item><title>How the first radios observed distant stars "+key+"</title><link>"+link+"</link>"+
    "<pubDate>"+new Date(pub).toUTCString()+"</pubDate>"+(byline?"<dc:creator>"+byline+"</dc:creator>":"")+
    "<description>What science can show us.</description></item>";
  return new Response('<rss version="2.0" xmlns:dc="http://purl.org/dc/elements/1.1/"><channel><title>Starlight</title>'+
    feedItem("recent",aged(.5))+feedItem("recent",aged(.5))+feedItem("stale",aged(8))+
    feedItem("unbound",aged(1),"https://foreign.example/p/unbound")+feedItem("future",aged(-1))+
    feedItem("anonymous",aged(1),undefined,"")+feedItem("other-author",aged(.25),undefined,"Guest Author")+
    feedItem("private",aged(2),"https://"+host+"/p/private?token=sec")+
    "</channel></rss>",{headers:{"content-type":"application/rss+xml","etag":"new-entries"}});
}
test("the 04 UTC intake polls registered author and Substack RSS only, preserving verified incremental metadata",async t=>{
  const f=await setup(t,["free"]);
  f.env.DISCOVER_DAILY_AUTHOR_RSS="true";
  const urls=[];
  f.channels=[channel(),channel("example1.substack.com",{is_substack:true}),channel("example2.substack.com",{is_substack:true}),
    channel("127.0.0.1"),channel("localhost"),channel("nytimes.com"),channel("bad.example.org",{feed_url:"https://bad.example.org/private/feed"})];
  const rows=[];
  f.poll=(url,init)=>{
    urls.push(url);
    assert.equal(init.redirect,"manual"); assert.equal(init.credentials,"omit");
    assert.equal(init.headers.get("Authorization"),null);
    return incoming(new URL(url).hostname);
  };
  f.arrivals=body=>{
    rows.push(body);
    return Response.json({accepted:1,skipped:0});
  };
  await scheduleDailyReading(f.env,clock("03:45"));
  assert.equal(f.tasks.length,0);
  await scheduleDailyReading(f.env,clock("04:00"));
  assert.equal(f.tasks.length,4);
  assert.deepEqual(f.tasks.map(t=>t.delaySeconds),[0,0,300,1]);
  assert.equal(f.tasks.some(t=>JSON.stringify(t.body).includes("https")),false);
  await f.drain();
  await scheduleDailyReading(f.env,clock("04:15"));
  const r=await f.read(base+"author-summary.json");
  assert.equal(r.feeds,4);
  assert.equal(r.substack_feeds,2);
  assert.equal(r.accepted,4);
  assert.equal(rows.length,4);
  for(const b of rows){
    assert.equal(b.items.length,1);
    assert.ok(b.items[0].canonical_url.endsWith("/p/recent"));
    assert.equal(b.items[0].author_name,"Jamie Doe");
    assert.deepEqual(Object.keys(b.items[0]).sort(),["author_name","canonical_url","published_at","summary","title"]);
  }
  await scheduleDailyReading(f.env,clock("04:30"));
  assert.equal(f.tasks.length,0);
  assert.deepEqual(urls,[...f.channels.slice(0,3),f.channels[5]].map(c=>c.feed_url));
  assert.deepEqual(f.calls,[]);
  assert.deepEqual(f.posts,[]);
});

test("the scheduled author reader commits only complete entries from large XML feeds",async t=>{
  const f=await setup(t,[]);
  f.env.DISCOVER_DAILY_AUTHOR_RSS="true";
  f.channels=[channel(),channel("toolong.example")];
  let requests=0;
  const rows=[];
  const large="<item><title>Incomplete item</title><description>"+"界".repeat(680_000)+"</description></item>";
  f.poll=async url=>{
    requests++;
    const host=new URL(url).hostname;
    const rss=await incoming(host).text();
    const body=host===site?rss.replace("</channel>",large+"</channel>"):rss.replace("<item>",large+"<item>");
    return new Response(body,{headers:{etag:"latest"}});
  };
  f.arrivals=body=>{
    rows.push(...body.items);
    return Response.json({accepted:body.items.length,skipped:0});
  };
  await scheduleDailyReading(f.env,clock("04:00"));
  const [ok,invalid]=f.tasks.map(x=>x.body);
  await f.drain();
  await scheduleDailyReading(f.env,clock("04:45"));
  assert.equal(requests,2);
  assert.equal(rows.length,1);
  assert.equal(rows[0].canonical_url,"https://"+site+"/p/recent");
  assert.equal((await f.read("discover/author-feed-state/v1/"+ok.digest)).etag,undefined);
  assert.equal(await f.read("discover/author-feed-state/v1/"+invalid.digest),undefined);
  assert.deepEqual((await f.read(base+"author-summary.json")).outcomes,{partial_feed:1,invalid_feed:1});
  assert.equal(f.posts.length,0);
});

test("the production mix spreads shared feeds across the pre-publication window",async t=>{
  const f=await setup(t,[]);
  f.env.DISCOVER_DAILY_AUTHOR_RSS="true";
  f.channels=[
    ...Array.from({length:9},(_,i)=>channel("medium.com",{feed_url:"https://medium.com/feed/user-"+i})),
    ...Array.from({length:219},(_,i)=>channel(i<153?"name-"+i+".substack.com":"alias-"+i+".example",{is_substack:true})),
    ...Array.from({length:163},(_,i)=>channel("journal-"+i+".example")),
  ];
  await scheduleDailyReading(f.env,clock("04:00"));
  const delays=f.tasks.map(task=>task.delaySeconds);
  assert.equal(delays.length,391);
  assert.deepEqual(delays.slice(0,9),[0,300,600,900,1200,1500,1800,2100,2400]);
  for(let i=10;i<228;i++)assert.ok([10,11].includes(delays[i]-delays[i-1]));
  assert.equal(delays[227],2400);
  assert.equal(Math.max(...delays),2400);
  assert.equal(f.posts.length,0);
});

test("Retry-After follows the host across consumers without losing validators or blocking other feeds",async t=>{
  const f=await setup(t,[]);
  f.env.DISCOVER_DAILY_AUTHOR_RSS="true";
  const host="journal.example.org";
  f.channels=[...["first","second","third"].map(key=>channel(host,{feed_url:"https://"+host+"/rss/"+key})),channel()];
  const requested=[];
  f.poll=url=>{
    requested.push(url);
    return url.endsWith("/first")?new Response(null,{status:429,headers:{"Retry-After":"3600"}}):incoming(new URL(url).hostname);
  };
  f.arrivals=()=>Response.json({accepted:1,skipped:0});
  await scheduleDailyReading(f.env,clock("04:00"));
  const [a,b,c,other]=f.tasks.splice(0).map(v=>v.body);
  const original={etag:"unchanged"};
  const validators="discover/author-feed-state/v1/"+a.digest;
  await f.bucket.put(validators,JSON.stringify(original));
  const before=Date.now();
  await f.execute(a);
  await f.execute(a);
  const stateKey="discover/author-feed-backoff/v1/"+readingDigest(host);
  const deadline=await f.read(stateKey);
  assert.ok(deadline>=before+3600_000);
  assert.deepEqual(await f.read(validators),original);
  await f.execute(b);
  await f.execute(other);
  assert.deepEqual(requested,[f.channels[0].feed_url,f.channels[3].feed_url]);
  await f.bucket.put(stateKey,JSON.stringify(before-1));
  await f.execute(c);
  await f.drain();
  await scheduleDailyReading(f.env,clock("04:45"));
  const r=await f.read(base+"author-summary.json");
  assert.deepEqual(r.outcomes,{http_429:1,origin_cooldown:1,processed:2});
  assert.equal(r.accepted,2);
  assert.equal(f.posts.length,0);
  assert.equal(f.tasks.length,0);
});

test("a failed cooldown write does not trigger a second upstream request",async t=>{
  const f=await setup(t,[]);
  f.env.DISCOVER_DAILY_AUTHOR_RSS="true";
  f.channels=[channel()];
  let polls=0;
  f.poll=()=>{polls++;return new Response(null,{status:429});};
  const put=f.bucket.put;
  f.bucket.put=(key,...args)=>key.startsWith("discover/author-feed-backoff/")?
    Promise.reject(new Error("offline")):put(key,...args);
  await scheduleDailyReading(f.env,clock("04:00"));
  await f.drain();
  await scheduleDailyReading(f.env,clock("04:15"));
  assert.deepEqual((await f.read(base+"author-summary.json")).outcomes,{http_429:1});
  assert.equal(polls,1);
  assert.equal(f.posts.length,0);
});

test("author validators follow a successful append, and no retries target a 429 feed",async t=>{
  const f=await setup(t,["free"]);
  f.env.DISCOVER_DAILY_AUTHOR_RSS="true";
  f.channels=[channel(),channel("limited.example.org")];
  let appends=0;
  f.arrivals=()=>new Response(null,{status:++appends===1?503:409});
  f.poll=url=>url.includes("limited")?new Response(null,{status:429}):incoming();
  await scheduleDailyReading(f.env,clock("04:00"));
  const [ok,slow]=f.tasks.splice(0);
  await f.execute(slow.body);
  await f.execute(ok.body);
  const staged = f.tasks.shift().body;
  await assert.rejects(()=>f.execute(staged),/author_intake_http_503/);
  await f.execute(ok.body,2);
  assert.equal(appends,2);
  const state=await f.read("discover/author-feed-state/v1/"+ok.body.digest);
  assert.equal(state.etag,undefined);assert.equal(state.pending,undefined);
  await scheduleDailyReading(f.env,clock("04:15"));
  const r=await f.read(base+"author-summary.json");
  assert.deepEqual(r.outcomes,{inactive:1,http_429:1});
  assert.equal(f.tasks.length,0);
});


test("a temporary tagging failure never re-spends, reclassifies or prematurely advances the cursor",async t=>{
  const f=await setup(t,["free","render"]);
  const old=article("old",{published_at:aged(21)});
  f.history.priority.push(old);
  f.cursor=old.id;
  f.feedback=()=>new Response(null,{status:503});
  const jobs=await startPaid(f);
  await f.execute(jobs[0].body);
  const batchCount=f.assessments.length;
  await assert.rejects(()=>f.execute(cycle),/reading_tags_http_503/);
  assert.equal((await f.read(PUBLISHED_READING_KEY)).items.length,3);
  assert.equal(await f.read(progressKey),undefined);
  f.feedback=null;
  f.bucket.store.get(base+"claims/publish").uploaded=new Date(aged());
  await f.execute(cycle);
  assert.equal((await f.read(progressKey)).cursors.priority,old.id);
  assert.deepEqual((await f.read(base+"complete.json")).tag_sync,{accepted:1,blocked:0});
  assert.equal(f.assessments.length,batchCount);
  assert.equal(f.posts.length,1);
});

test("old partial-coverage validators cannot skip the first complete intake",async t=>{
  const f=await setup(t,["free"]);
  f.env.DISCOVER_DAILY_AUTHOR_RSS="true";
  f.channels=[channel()];
  await scheduleDailyReading(f.env,clock("04:00"));
  const [{body}]=f.tasks;
  await f.bucket.put("discover/author-feed-state/v1/"+body.digest,JSON.stringify({etag:"old",modified:aged()}));
  f.poll=(_url,init)=>{
    assert.equal(init.headers.get("If-None-Match"),null);
    assert.equal(init.headers.get("If-Modified-Since"),null);
    return new Response("<rss version=\"2.0\"><channel><title>Eligible feed</title></channel></rss>");
  };
  await f.drain();
  await scheduleDailyReading(f.env,clock("04:15"));
  assert.deepEqual((await f.read(base+"author-summary.json")).outcomes,{no_recent_items:1});
});

test("author channel evidence upgrades a custom personal feed to RSS-only with required bylines", async t=>{
  const f=await setup(t,[]);
  f.env.DISCOVER_DAILY_AUTHOR_RSS="true";
  f.channels=[channel(site,{requires_byline:false})];
  f.poll=async()=>new Response((await incoming().text()).replace("<channel>","<channel><generator>Substack</generator>")
    .replace("</channel>",`<item><title>Anonymous post that must be excluded</title><link>https://${site}/p/anonymous</link>
      <pubDate>${new Date(aged(1)).toUTCString()}</pubDate></item></channel>`));
  const rows=[];
  f.arrivals=b=>{rows.push(b);return Response.json({accepted:b.items.length,skipped:0});};
  await scheduleDailyReading(f.env,clock("04:00"));
  await f.drain();
  assert.equal(rows.length,1);
  assert.equal(rows[0].is_substack,true);
  assert.deepEqual(rows[0].items.map(i=>i.canonical_url),["https://"+site+"/p/recent"]);
  assert.deepEqual(await f.read("discover/rss-only/v1.json"),[site]);
  await scheduleDailyReading(f.env,clock("04:15"));
  assert.equal((await f.read(base+"author-summary.json")).substack_feeds,1);
  assert.deepEqual(f.calls,[]);
});

test("an empty channel following a native Substack redirect still constrains cross-day work",async t=>{
  const f=await setup(t,["free"]);
  f.env.DISCOVER_DAILY_AUTHOR_RSS="false";
  await f.bucket.delete(marker);
  rssFixture(f);
  await f.bucket.put("discover/rss-only/v1.json",JSON.stringify(["known.example"]));
  const original=globalThis.fetch;
  const requests=[];
  globalThis.fetch=async(input,init)=>{
    const url=String(input);
    if(url===f.directory.feed_url){
      requests.push(url);
      return new Response(null,{status:301,headers:{location:"https://letters.substack.com/feed"}});
    }
    if(url==="https://letters.substack.com/feed"){
      requests.push(url);
      return new Response("<rss version='2.0'><channel><title>Letters</title></channel></rss>");
    }
    return original(input,init);
  };
  try {
    await scheduleDailyReading(f.env,clock());
    await f.drain();
    assert.deepEqual(requests,[f.directory.feed_url,"https://letters.substack.com/feed"]);
    assert.deepEqual(await f.read("discover/rss-only/v1.json"),["known.example",site]);
    assert.equal((await f.read(base+"complete.json")).selected,0);
    assert.deepEqual(f.calls,[]);
  }finally{globalThis.fetch=original;}
});

test("daily intake keeps first-party feed addresses separate from proof and payment keys",async t=>{
  const f=await setup(t,["slash","plain","alias","marked-alias","downgrade"]);
  const baseUrl="https://"+site+"/articles/";
  const source={slug:"journal",name:"Research Journal",domain:site,feedUrl:f.directory.feed_url,topics:["science"],qualityWeight:0.8};
  const rss=links=>'<rss version="2.0"><channel><title>Research Journal</title>'+links.map(url=>
    "<item><link>"+url+"</link><title>The expansion of the universe and the work of observatories</title></item>").join("")+"</channel></rss>";
  const parsed=parseRssOrAtomFeed(rss([baseUrl+"slash/",baseUrl+"slash",baseUrl+"plain","https://other.example/path/"]),source);
  assert.equal(parsed.length,3);
  assert.equal(parsed[0].canonical_url,baseUrl+"slash");
  assert.equal(parsed[0].feed_trailing_slash,true);
  assert.equal(parsed[1].feed_trailing_slash,undefined);
  assert.equal(parsed[2].feed_trailing_slash,undefined);
  f.items[0].feed_trailing_slash=parsed[0].feed_trailing_slash;
  await f.save();
  const moved=u=>new Response(null,{status:301,headers:{Location:u}});
  const www=baseUrl.replace("https://","https://www.");
  f.origin=url=>{
    if(url===baseUrl+"alias")return moved(www+"alias");
    if(url===www+"alias")return moved(www+"alias/");
    if(url===baseUrl+"marked-alias")return moved(www+"marked-alias");
    if([baseUrl+"slash",baseUrl+"downgrade"].includes(url))return moved(url.replace("https:","http:")+"/");
    const doc=html(!url.includes("marked")).replace("<head>",'<head><link rel="canonical" href="'+url+'">');
    return new Response(doc,{headers:{"content-type":"text/html"}});
  };
  await f.start();await f.drain();
  const report=await f.read(base+"complete.json");
  assert.deepEqual(f.posts,[]);
  assert.equal(report.qualified_gaps,0);
  assert.equal(report.free.saved,3);
  assert.ok(!f.calls.includes(baseUrl+"slash"));
  assert.ok(f.calls.includes(baseUrl+"slash/"));
  assert.equal(f.calls.length,8);
  const current=await f.read(PUBLISHED_READING_KEY);
  assert.deepEqual(current.items.map(i=>i.canonical_url).sort(),["alias","plain","slash"].map(p=>baseUrl+p));
  assert.ok(current.items.every(i=>!("feed_trailing_slash" in i || "direct_publisher" in i)));
  for(const u of current.items.map(i=>i.canonical_url)){
    const body=await f.read(readingKey(u));
    assert.equal(body.canonical_url,u);
    assert.equal(body.access_state,"public_full");
    assert.equal(await f.read(readingKey(u+"/")),undefined);
  }
});

test("D-A01 same evidence for fresh and history; withdrawal, text, spelling, expiry and rubric are hard gates", async t => {
  const { harness } = await import("./fixtures/reading-inventory.mjs");
  const { reviewReading } = await import("../reading-inventory.ts");
  const f = await setup(t, ["current", "previous"]);
  const at = Date.now();
  const [today, old] = f.items;
  old.published_at = aged(260);
  old.discovered_at = aged(90);
  const h = harness(f.items, at);
  t.after(() => h.ports.close());
  const count = f.assessments.length;
  const evidence = h.proofs.get(old.id);
  const scope = h.approvals.get(old.id);
  const check = async (status, evidenceOverride = {}, auth = scope) => {
    const result = await reviewReading({}, old, auth, { ...evidence, ...evidenceOverride }, at);
    assert.equal(result.status, status);
    if (status !== "eligible") assert.equal(result.until, undefined);
  };
  await check("eligible");
  assert.equal((await reviewReading({}, today, h.approvals.get(today.id), h.proofs.get(today.id), at)).status, "eligible");
  await check("authority", {}, { ...scope, current: null });
  await check("authority", {}, { ...scope, current: { ...old, source_id: randomUUID() } });
  await check("authority", {}, { ...scope, authorizedUntil: at });
  await check("authority", {}, { ...scope, rssOnly: new Set([old.source_domain]) });
  await check("quality", { assessment: { ...evidence.assessment, jev_composite_score: 0 } });
  await check("evidence", { assessment: { ...evidence.assessment, jev_evidence_hash: "wrong" } });
  await check("evidence", { assessment: undefined });
  await check("evidence", { proof: undefined });
  await check("expired", { assessment: { ...evidence.assessment, jev_assessed_at: aged(8) } });
  for (const delta of [1, -READING_TTL]) {
    await check("expired", { proof: { ...evidence.proof, uploadedAt: at + delta } });
  }
  for (const change of [
    { canonical_url: today.canonical_url }, { access_state: "paywall_preview" },
    { quality_signals: { word_count: 199 } }, { markdown_body: "" }, { blocks: [] },
  ]) await check("unreadable", { proof: { ...evidence.proof, article: { ...evidence.proof.article, ...change } } });
  const nearExpiry = await reviewReading({}, old, scope, {
    ...evidence, proof: { ...evidence.proof, uploadedAt: at - READING_TTL + 1 },
  }, at);
  assert.equal(nearExpiry.until, at + 1);
  assert.equal(f.assessments.length, count);
  assert.equal(f.calls.length, 0);
  assert.equal(f.posts.length, 0);
});

test("D-A01 one-page budgets advance intake and history, honor a frozen horizon and recover a late row", async t => {
  const { harness } = await import("./fixtures/reading-inventory.mjs");
  const f = await setup(t, ["a", "b", "c", "d", "e", "f", "late"]);
  const at = Date.now();
  const rows = f.items.slice(0, 6);
  rows.forEach((item, i) => {
    item.discovered_at = new Date(at - (i % 2 ? 4 * 86400_000 : 5000)).toISOString();
    item.id = "00000000-0000-4000-8000-" + String(i + 2).padStart(12, "0");
  });
  const h = harness(rows, at);
  t.after(() => h.ports.close());
  assert.equal(await h.run(0), null);
  assert.equal(h.pages.length, 0);
  const first = await h.run(1);
  assert.equal(first.lane, "intake");
  assert.equal(first.counts.eligible, 1);
  assert.equal(first.exhaustedWindow, false);
  const late = f.items.at(-1);
  late.id = "00000000-0000-4000-8000-000000000001";
  late.discovered_at = new Date(at - 1000).toISOString();
  rows.push(late);
  const { makeProof } = await import("./fixtures/reading-inventory.mjs");
  h.proofs.set(late.id, makeProof(late, late, at));
  h.approvals.set(late.id, { current: late, authorizedUntil: at + 100000, rssOnly: new Set() });
  const lanes = [first.lane];
  for (let i = 1; i < 6; i++) lanes.push((await h.run(1)).lane);
  assert.deepEqual(lanes, ["intake","sweep","intake","sweep","intake","sweep"]);
  assert.equal(h.ports.snapshot().outcomes.length, 6);
  assert.equal(h.pages[0].through, h.pages[2].through);
  assert.equal(h.pages[2].through, h.pages[4].through);
  assert.ok(h.pages.every(p => p.limit === 1));
  assert.equal(await h.run(2), null);
  assert.equal(h.pages.length, 6, "an empty same-time delivery never rescans prior work");
  assert.equal(await h.run(2, randomUUID(), at + 3000).then(r => r.lane), "intake");
  const retryAt = at + 6 * 3600_000;
  for (const scope of h.approvals.values()) scope.authorizedUntil = retryAt + 100000;
  for (let guard = 0; guard < 10; guard++) if (!await h.run(2, randomUUID(), retryAt)) break;
  assert.equal(await h.run(2, randomUUID(), retryAt), null);
  assert.equal(h.ports.snapshot().outcomes.length, 7);
  assert.ok(h.ports.snapshot().outcomes.every(r => r.status === "eligible"));
  const persisted = JSON.stringify(h.ports.snapshot());
  for (const article of rows) {
    assert.ok(!persisted.includes(article.title));
    assert.ok(!persisted.includes(article.canonical_url));
  }
  assert.ok(!persisted.includes("Synthetic public text"));
});

test("D-A01 interrupted transaction and lost ACK do not skip or double-commit a batch", async t => {
  const { harness } = await import("./fixtures/reading-inventory.mjs");
  const f = await setup(t, ["one", "two", "three"]);
  const h = harness(f.items, Date.now());
  t.after(() => h.ports.close());
  const key = randomUUID();
  h.ports.failBeforeCommit = true;
  await assert.rejects(h.run(1, key), /interrupted/);
  assert.equal(h.ports.snapshot().version, 0);
  assert.equal(h.ports.snapshot().outcomes.length, 0);
  h.ports.failBeforeCommit = false;
  h.ports.loseAck = true;
  await assert.rejects(h.run(1, key), /lost_ack/);
  const before = h.ports.snapshot();
  assert.equal(before.version, 1);
  assert.equal(before.receipts.length, 1);
  h.ports.loseAck = false;
  const result = await h.run(1, key);
  assert.deepEqual(result, JSON.parse(before.receipts[0].payload));
  assert.deepEqual(before, h.ports.snapshot());
  assert.equal(h.pages.length, 2);
  const raced = await Promise.allSettled([h.run(1), h.run(1)]);
  assert.equal(raced.filter(p => p.status === "fulfilled").length, 1);
  assert.equal(h.ports.snapshot().version, 2);
  assert.equal(h.ports.snapshot().receipts.length, 2);
});

test("D-A01 no hidden admission from unavailable authority, stale proof, duplicate aliases or a bad cursor", async t => {
  const { harness } = await import("./fixtures/reading-inventory.mjs");
  const f = await setup(t, ["a", "b", "c", "d"]);
  const at = Date.now();
  const [a,b,c,d] = f.items;
  b.canonical_url = a.canonical_url;
  const h = harness(f.items, at);
  t.after(() => h.ports.close());
  h.approvals.delete(c.id);
  h.proofs.delete(d.id);
  const read = h.ports.read;
  h.ports.read = async () => ({items: [], scanned: 0, next_cursor: randomUUID()});
  await assert.rejects(h.run(1), /invalid_inventory_checkpoint/);
  h.ports.read = read;
  const verify = h.ports.verify;
  h.ports.verify = async () => { throw new Error("unavailable"); };
  await assert.rejects(h.run(4), /unavailable/);
  assert.equal(h.ports.snapshot().version, 0);
  h.ports.verify = verify;
  const result = await h.run(4);
  assert.equal(result.counts.alias, 2);
  assert.equal(result.counts.authority, 1);
  assert.equal(result.counts.evidence, 1);
  assert.equal(result.counts.eligible, 0);
  assert.ok(h.ports.snapshot().outcomes.every(x => x.status !== "eligible"));
  await assert.rejects(h.run(65), /invalid_inventory_request/);
});

test("D-A01 a durable receipt is not authorization at projection; no stale, hidden or ambiguous edition", async t => {
  const { harness } = await import("./fixtures/reading-inventory.mjs");
  const { currentInventoryWindow } = await import("../reading-inventory.ts");
  const f = await setup(t, ["first", "withdrawn", "missing", "revision"]);
  const at = Date.now();
  const h = harness(f.items, at);
  const [a,b,c,d] = f.items;
  t.after(() => h.ports.close());
  const current = (items = f.items, now = at) => currentInventoryWindow({}, items, h.ports, () => now);
  assert.deepEqual(await current(), []);
  const committed = await h.run(4);
  assert.equal(committed.counts.eligible, 4);
  const before = h.ports.snapshot();
  assert.deepEqual(await current(), f.items);
  h.approvals.get(b.id).current = null;
  h.proofs.delete(c.id);
  h.approvals.get(d.id).current = { ...d, published_at: aged(8) };
  assert.deepEqual(await current(), [a]);
  assert.deepEqual(await current([a, { ...a, id: randomUUID() }]), []);
  assert.deepEqual(await current(f.items, at + 100000), []);
  assert.deepEqual(h.ports.snapshot(), before);
  await assert.rejects(current(Array(65).fill(a)), /invalid_inventory_window/);
  const bad = { ...h.ports, begin: async () => ({
    generation: before.version, progress: { ...JSON.parse(before.progress), next: "unknown" },
  }) };
  const { reviewInventoryBatch } = await import("../reading-inventory.ts");
  await assert.rejects(reviewInventoryBatch({}, bad, randomUUID(), 1), /invalid_inventory_progress/);
});

test("Joint RC: a personal read or an eight-card edition cannot shrink durable qualification", async t => {
  // All storage, source policy, classifier, and the paired private response below
  // are synthetic. Exercise the *actual* ranking, service and projection functions.
  // The second fixture bucket models a future reviewed publication authority,
  // not an existing permission or an alternative production fallback.
  const { harness } = await import("./fixtures/reading-inventory.mjs");
  const { sealedInventoryWindow } = await import("../reading-inventory.ts");
  const { publishedReadingEventKey } = await import("../discover.ts");
  const f = await setup(t, []);
  const rows = Array.from({length: 140}, (_, i) => article("review-" + i, {
    published_at: i >= 8 ? aged(730) : now,
    discovered_at: i >= 8 ? aged(127) : now,
    acquisition_lane: i >= 8 ? "archive" : "recent",
    reading_time_minutes: i % 2 ? 12 : 4,
  }));
  // The local mock rubric returns deterministic, bounded evidence.
  for (let n = 0; n < rows.length; n += 10) {
    await assessCatalogBatch(f.env, rows.slice(n, n + 10));
  }
  const at = Date.now();
  const h = harness(rows, at);
  t.after(() => h.ports.close());
  const providerCalls = f.assessments.length;
  h.approvals.delete(rows[137].id);
  h.proofs.delete(rows[138].id);
  h.proofs.get(rows[139].id).proof.article.access_state = "paywall_preview";
  const delivery = randomUUID();
  const first = await h.run(64, delivery);
  assert.deepEqual(await h.run(64, delivery), first);
  const batches = [first];
  while (batches.length < 8) {
    const result = await h.run(64);
    if (!result) break;
    batches.push(result);
  }
  assert.deepEqual(batches.map(x => x.scanned), [8, 64, 64, 4]);
  assert.equal(batches.reduce((n, batch) => n + batch.counts.eligible, 0), 137);
  const before = h.ports.snapshot();
  assert.equal(before.outcomes.length, 140);
  const stamp = readingDigest("offline-authority-revision");
  const ports = { ...h.ports, authorityStamp: async () => stamp };
  const sealed = (group, context = ports, clock = () => at) =>
    sealedInventoryWindow({}, group, stamp, context, clock);
  const projection = async () => {
    const results = [];
    for (let i = 0; i < rows.length; i += 64) results.push(...await sealed(rows.slice(i,i+64)));
    return results;
  };
  const qualified = await projection();
  assert.deepEqual(qualified.map(r => r.id), rows.slice(0,137).map(r => r.id));
  const main = qualified.slice(0,8);
  assert.equal(qualified.filter(r => r.acquisition_lane === "archive").length,129);
  assert.equal(new Set(qualified.map(r=>r.source_domain)).size,1);

  const makeEdition = async (inventory) => {
    const bucket = setupStore();
    // No HTTP or real bucket. The same 137 current proof objects back both
    // snapshots. The only difference should be their article membership.
    for (const row of qualified) {
      const raw=JSON.stringify(h.proofs.get(row.id).proof.article);
      const body=await bucket.put(readingKey(row.canonical_url),raw);
      body.size=Buffer.byteLength(raw);
    }
    await bucket.put(PUBLISHED_READING_KEY, JSON.stringify({
      ...f.snapshot, generated_at:new Date().toISOString(), automated:true, item_count:inventory.length, items:inventory,
    }));
    await bucket.put(DISCOVER_CATALOG_R2_KEY, JSON.stringify({...f.snapshot,items:qualified}));
    return { DISCOVER_AUTOMATIC_READING:"true", DISCOVER_PUBLIC_READING:"true", CONTENT_BUCKET:bucket,
      BACKEND_ORIGIN:f.env.BACKEND_ORIGIN, WORKER_SHARED_SECRET:f.env.WORKER_SHARED_SECRET };
  };
  const narrow=await makeEdition(main), horizon=await makeEdition(qualified);
  const rank = buildSectionItems("top_picks", qualified, {nowMs:at,preferredTopics:new Set(),profile:null});
  const bodyDigest = row=>readingDigest(row.canonical_url);
  const hidden=new Set(rank.slice(0,96).map(x=>bodyDigest(x.item)));
  const page = async (env, cursor, mask, expect = 200) => {
    let calls=0;
    const rsp=await handleDiscoverSectionPage(new Request("https://local.invalid/v1/discover/sections/top_picks?user_id=test&limit=50&cursor="+encodeURIComponent(cursor)), "top_picks", env, undefined, async keys=>{
      assert.equal(++calls,1);
      const hashes=keys.split(",");
      assert.ok(hashes.length<=96);
      const denied=hashes.flatMap((k,i)=>mask.has(k)?[i]:[]);
      return new Response(null,{status:204,headers:{"X-ReaderPod-Discover-Policy":"completed-v3","X-ReaderPod-Discover-Completed-V3":denied.join(",")||"-"}});
    });
    assert.equal(rsp.status,expect);
    return rsp.json();
  };
  const collect=async (env,mask)=>{
    const seen=new Set(), visited=new Set();
    let cursor="0";
    while(cursor) {
      assert.ok(!visited.has(cursor) && visited.size<150);
      visited.add(cursor);
      const out=await page(env,cursor,mask);
      for(const card of out.cards) {
        assert.ok(!seen.has(card.canonical_url) && !mask.has(bodyDigest(card)));
        seen.add(card.canonical_url);
      }
      cursor=out.next_cursor;
    }
    return seen;
  };
  const allURLs=xs=>new Set(xs.map(row=>row.canonical_url));
  assert.deepEqual(await collect(narrow,new Set()),allURLs(main));
  assert.deepEqual(await collect(horizon,new Set()),allURLs(qualified));
  const sparse=await page(horizon,"0",hidden);
  assert.deepEqual(sparse.cards,[]);
  assert.equal(sparse.continuation_state,"scan");
  assert.ok(sparse.next_cursor);
  const unread=await collect(horizon,hidden);
  assert.deepEqual(unread,allURLs(qualified.filter(x=>!hidden.has(bodyDigest(x)))));
  assert.equal(unread.size,41);
  const old=qualified[116];
  assert.equal(await publishedReadingEventKey(narrow,old.canonical_url),null);
  assert.equal(await publishedReadingEventKey(horizon,old.canonical_url),bodyDigest(old));
  assert.deepEqual(h.ports.snapshot(),before);
  h.approvals.delete(old.id);
  const revoked=await projection();
  assert.equal(revoked.length,136);
  assert.ok(!revoked.find(r=>r.id===old.id));
  // Never rely on the previous successful projection after a revocation.
  const next=await makeEdition(revoked);
  assert.equal(await publishedReadingEventKey(next,old.canonical_url), null);
  assert.equal((await page(next,sparse.next_cursor,hidden,400)).code,"invalid_cursor");
  const visible=await collect(next,hidden);
  assert.ok(!visible.has(old.canonical_url));
  let samples=0;
  await assert.rejects(sealed(qualified.slice(0,4),{
    ...ports, authorityStamp:async()=>++samples===1?stamp:readingDigest("new-policy"),
  }),/inventory_authority_changed/);
  assert.equal(samples,2);
  await assert.rejects(sealed(qualified.slice(0,4),{
    ...ports, authorityStamp:async()=>readingDigest("cut-over"),
  }),/inventory_authority_changed/);
  await assert.rejects(sealed(qualified.slice(0,4),{
    ...ports, authorityStamp:async()=>{throw Error("offline");},
  }),/offline/);
  await assert.rejects(sealed(qualified.slice(0,65)), /invalid_inventory_window/);
  let time=at;
  let leaseChecks=0;
  assert.deepEqual(await sealed(qualified.slice(0,4),{
    ...ports, authorityStamp:async()=>{ if(++leaseChecks===2)time+=100000;return stamp; },
  },()=>time),[]);
  assert.equal(leaseChecks,2);
  assert.equal(f.assessments.length,providerCalls);
  assert.equal(f.calls.length+f.posts.length+f.tasks.length,0);
  assert.deepEqual(h.ports.snapshot(),before);
});

function chartFixture() {
  const source=CURATED_DISCOVER_SOURCES.find(row=>row.adapter==="apple_podcasts_episodes");
  assert.ok(source);
  const directory={
    is_active:true,is_withdrawn:false,slug:source.slug, name:source.name, domain:source.domain, feed_url:source.feedUrl, adapter:source.adapter,
    kind:source.kind, source_category:source.sourceCategory,
  };
  const episodes=parseApplePodcastsTopEpisodesJson({feed:{results:[{
    id:"0123",name:"The science of observatories",kind:"podcast-episodes",
    artistName:"Synthetic Interview",url:"https://podcasts.apple.com/us/podcast/test/id999?i=0123",releaseDate:now
  }]}},source,now);
  assert.equal(episodes.length,1);
  for (const it of episodes) {
    it.daily_feed_key = readingDigest(JSON.stringify([source.feedUrl, source.domain, source.adapter]));
  }
  return {directory,episodes};
}

async function podcastEdition(t) {
  const f=await setup(t,[]);
  const {directory,episodes}=chartFixture();
  Object.assign(f.directory,directory);
  const save = (rows=episodes,release=now) => f.bucket.put(PUBLISHED_READING_KEY,JSON.stringify({
    ...f.snapshot,items:rows,item_count:rows.length,automated:true,run_completed_at:release,podcast_sources_checked:true
  }));
  await save();
  await f.bucket.put(base+"complete.json","{}");
  const peek=async()=>{
    const pending=[];
    const out=await (await handleDiscoverSectionPage(
      new Request("https://api.example/v1/discover/sections/top_picks"),"top_picks",f.env,
      {waitUntil(job){pending.push(job);}}
    )).json();
    await Promise.all(pending);
    const current=await f.read(PUBLISHED_READING_KEY);
    return [current.items.length,out.cards?.length ?? null];
  };
  return { f, save, peek, episode:episodes[0] };
}

test("D-A05 a withdrawn podcast leaves reader shelves without an hourly rewrite of the edition",async t=>{
  const {f,peek}=await podcastEdition(t);
  const active=await peek();
  const hydrated=f.tasks.map(task=>task.body.kind);
  assert.ok(hydrated.every(kind=>["publisher_brand_enrich","author_enrich"].includes(kind)));
  await scheduleDailyReading(f.env,clock("06:00"));
  assert.deepEqual(await peek(),[1,1]);
  f.directory.is_active=false;
  f.directory.is_withdrawn=true;
  await scheduleDailyReading(f.env,clock("07:00"));
  const withdrawn=await peek();
  assert.deepEqual(active,[1,1]);
  assert.deepEqual(withdrawn,[1,0]);
  assert.deepEqual(f.tasks.map(task=>task.body.kind),hydrated);
  assert.equal(f.calls.length+f.posts.length,0);
  assert.equal((await f.read(PUBLISHED_READING_KEY)).podcast_sources_checked,true);
});

test("D-A05 episode age and the current canonical edition apply equally to server projections",async t=>{
  const {f,save,peek,episode}=await podcastEdition(t);
  const allows=await readingFilter(f.env);
  assert.equal(allows(episode),true);
  assert.equal(allows({...episode,url:"https://other.invalid"}),false);
  assert.equal(allows({...episode,canonical_url:episode.canonical_url+"0"}),false);
  assert.equal(allows({...episode,content_kind:"article"}),false);
  await save([episode],aged(2));
  assert.deepEqual(await peek(),[1,0]);
  assert.equal((await readingFilter(f.env))(episode),false);
  await save([episode],"bad");
  assert.equal((await readingFilter(f.env))(episode),false);
  await save([episode],aged(-1));
  assert.equal((await readingFilter(f.env))(episode),false);
  await save([]);
  assert.equal((await readingFilter(f.env))(episode),false);
  assert.equal(f.tasks.length+f.calls.length+f.posts.length,0);
});

test("D-A05 disabled, missing or conflicting authorities and invalid episode identity cannot appear after recheck",async t=>{
  const {f,save,peek,episode}=await podcastEdition(t);
  const disabled={...f.directory,is_active:false};
  const missing={...f.directory,slug:"other",feed_url:"https://other.invalid/feed"};
  const retired={...f.directory,is_withdrawn:true,feed_url:f.directory.feed_url+"/"};
  for(const entries of [[disabled],[missing],[retired,f.directory],[f.directory,retired]]){
    f.directoryRows=entries;
    await save();
    await scheduleDailyReading(f.env,clock("06:00"));
    assert.deepEqual(await peek(),[1,0]);
  }
  f.directoryRows=[f.directory];
  for(const fields of [
    {source_domain:"other.invalid"},{source_slug:"unrecognized"},
    {rights_state:"blocked"}, {jev_triage_action:"suppress_from_discover"},
    {canonical_url:"https://other.invalid/us/podcast/test/id999?i=0123"},
  ]){
    await save([{...episode,...fields}]);
    await scheduleDailyReading(f.env,clock("06:00"));
    assert.deepEqual(await peek(),[1,0]);
  }
  assert.equal(f.tasks.length+f.calls.length+f.posts.length,0);
});

for(const withdrawn of [false,true]){
  test("D-A05 new edition keeps approved article independently of chart withdrawal="+withdrawn,async t=>{
    const f=await setup(t,["free"]);
    const {directory,episodes}=chartFixture();
    f.directoryRows=[f.directory,directory];
    f.items.push(...episodes);
    await f.save();
    // The source can be paused after collection or after selection.
    const jobs=await startFree(f);
    assert.equal(jobs.length,1);
    directory.is_withdrawn=withdrawn;
    for(const msg of jobs)await f.execute(msg.body);
    await f.execute(cycle);
    const release=await f.read(PUBLISHED_READING_KEY);
    assert.equal(release.items.length,withdrawn?1:2);
    assert.equal(release.podcast_item_count,withdrawn?0:1);
    const allow=await readingFilter(f.env);
    assert.equal(allow(f.items[0]),true);
    assert.equal(allow(episodes[0]),!withdrawn);
    assert.equal(f.posts.length,0);
  });
}

test("D-A05 absent authority cannot refresh a podcast-only snapshot",async t=>{
  const {f,peek}=await podcastEdition(t);
  f.unavailable=true;
  await scheduleDailyReading(f.env,clock("06:00"));
  assert.deepEqual(await peek(),[1,null]);
  assert.equal(f.tasks.length+f.calls.length+f.posts.length,0);
});

test("D-A05 hourly ticks cannot grant unverified podcast access or extend its lifetime",async t=>{
  const {f,peek,episode}=await podcastEdition(t);
  const release=aged(.92);
  await f.bucket.put(PUBLISHED_READING_KEY,JSON.stringify({
    ...f.snapshot,items:[episode],automated:true,run_completed_at:release,item_count:1
  }));
  assert.deepEqual(await peek(),[1,0]);
  await scheduleDailyReading(f.env,clock("08:00"));
  assert.deepEqual(await peek(),[1,0]);
  const verified=await f.read(PUBLISHED_READING_KEY);
  assert.equal(verified.podcast_sources_checked,undefined);
  assert.equal(verified.run_completed_at,release);
});

test("D-A05 a missing public projection cannot leave a phantom episode count",async t=>{
  const {f,save}=await podcastEdition(t);
  const list=f.bucket.list;
  const fetchFeed=()=>handleDiscoverFeed(new Request("https://api.example/v1/discover/feed"),f.env,context);
  // Home must not perform full-directory R2 LIST on refresh.
  f.bucket.list=async()=>{throw Error("Home must not LIST");};
  f.unavailable=true;
  const missing=await fetchFeed();
  assert.equal(missing.status,503);
  assert.equal(missing.headers.get("Cache-Control"),"private, no-store");
  assert.deepEqual(await missing.json(),{code:"discover_selection_unavailable"});
  f.unavailable=false;
  const restored=await fetchFeed();
  assert.equal(restored.status,200);
  assert.equal((await restored.json()).podcast_item_count,1);
  f.bucket.list=list;
  await save([]);
  const present=await fetchFeed();
  assert.equal(present.status,200);
  const feed=await present.json();
  assert.equal(feed.item_count,0);
  assert.equal(feed.podcast_item_count,0);
  assert.deepEqual(feed.sections.flatMap(section=>section.cards),[]);
});

function arrivalFixture(size, reversed = false) {
  const items = Array.from({ length: size }, (_, i) => {
    const date = new Date(Date.now() - (i + 1) * 60_000).toUTCString();
    return `<item><title>How observatories collect radio signals case ${i}</title>` +
      `<link>https://${site}/p/radio-${i}</link><pubDate>${date}</pubDate>` +
      "<dc:creator>Jamie Doe</dc:creator><description>Radio astronomy measurements.</description></item>";
  });
  const entries = (reversed ? items.reverse() : items).join("");
  return new Response('<rss version="2.0" xmlns:dc="http://purl.org/dc/elements/1.1/">' +
    '<channel><title>Starlight</title>' + entries + "</channel></rss>", {
    headers: { etag: reversed ? '"B"' : '"A"', "content-type": "application/rss+xml" },
  });
}

async function setupArrivals(t, size) {
  t.mock.timers.enable({ apis: ["Date"], now: clock("04:00").getTime() });
  const f = await setup(t, []);
  f.env.DISCOVER_DAILY_AUTHOR_RSS = "true";
  f.channels = [channel()];
  f.validators = [];
  f.known = new Set();
  f.sent = [];
  f.poll = (_url, init) => {
    const tag = init.headers.get("if-none-match");
    f.validators.push(tag);
    return tag ? new Response(null, { status: 304 }) : arrivalFixture(size);
  };
  f.arrivals = body => {
    const before = f.known.size;
    assert.ok(body.items.length > 0 && body.items.length <= 10);
    f.sent.push(body.items.map(i => i.canonical_url));
    for (const row of body.items) {
      assert.deepEqual(Object.keys(row).sort(), ["author_name","canonical_url","published_at","summary","title"]);
      assert.equal(row.author_name, "Jamie Doe");
      f.known.add(row.canonical_url);
    }
    const accepted = f.known.size - before;
    return Response.json({ accepted, skipped: body.items.length - accepted });
  };
  await scheduleDailyReading(f.env, clock("04:00"));
  f.cursorKey = "discover/author-feed-state/v1/" + f.tasks[0].body.digest;
  await f.execute(f.tasks.shift().body);
  assert.equal(f.validators.length, 1);
  assert.equal(f.sent.length, 0);
  assert.equal((await f.read(f.cursorKey)).pending.cursor, 0);
  assert.equal(f.tasks.length, 1);
  assert.equal(f.tasks[0].delaySeconds, 2);
  return f;
}

test("complete intake across POST, parser and shard boundaries, one conditional poll next day", async t => {
  const f = await setupArrivals(t, 1001);
  await f.execute(f.tasks.shift().body);
  assert.equal(f.known.size, 10);
  assert.equal(f.tasks.length, 1);
  assert.deepEqual(Object.keys(f.tasks[0].body).sort(), ["day", "digest", "kind"]);
  assert.equal((await f.read(f.cursorKey)).pending.cursor, 10);
  assert.equal((await f.read(f.cursorKey)).etag, undefined);
  await f.drain();
  await scheduleDailyReading(f.env, clock("04:15"));
  assert.equal(f.known.size, 1001);
  assert.equal(f.sent.length, 101);
  assert.equal(f.sent.at(-1).length, 1);
  assert.equal((await f.read(base + "author-summary.json")).accepted, 1001);
  assert.equal((await f.read(f.cursorKey)).etag, '"A"');
  assert.equal((await f.read(f.cursorKey)).pending, undefined);
  t.mock.timers.tick(86400_000);
  await scheduleDailyReading(f.env, new Date());
  await f.drain();
  assert.deepEqual(f.validators, [null, '"A"']);
  assert.equal(f.sent.length, 101);
  assert.equal(f.posts.length, 0);
});

test("lost ACK, malformed count and conditional write conflict retry only the immutable pending batch", async t => {
  const f = await setupArrivals(t, 23);
  await f.execute(f.tasks.shift().body);
  const continuation = f.tasks.shift().body;
  f.poll = () => assert.fail("must not re-poll a changed representation while one is pending");
  const append = f.arrivals;
  f.arrivals = body => { append(body); throw new Error("lost_ack"); };
  await assert.rejects(f.execute(continuation), /lost_ack/);
  assert.equal(f.known.size, 20);
  assert.equal((await f.read(f.cursorKey)).pending.cursor, 10);
  f.arrivals = () => Response.json({ accepted: 0, skipped: 9 });
  await assert.rejects(f.execute(continuation), /invalid_author_ack/);
  assert.equal((await f.read(f.cursorKey)).pending.cursor, 10);
  f.arrivals = append;
  const put = f.bucket.put;
  f.bucket.put = (key, ...rest) => key === f.cursorKey ? null : put(key, ...rest);
  await assert.rejects(f.execute(continuation), /author_checkpoint_race/);
  assert.equal((await f.read(f.cursorKey)).pending.cursor, 10);
  f.bucket.put = put;
  await f.execute(continuation);
  await f.drain();
  assert.equal(f.known.size, 23);
  assert.deepEqual(f.sent[1], f.sent[2]);
  assert.deepEqual(f.sent[1], f.sent[3]);
  assert.equal((await f.read(f.cursorKey)).etag, '"A"');
  assert.deepEqual((await f.read(f.cursorKey)).finished.result, { outcome: "processed", accepted: 13, skipped: 10 });
});

test("restart drains the previous captured window before reading a new, reordered representation", async t => {
  const f = await setupArrivals(t, 21);
  await f.execute(f.tasks.shift().body);
  const prior = f.tasks.shift().body;
  assert.equal((await f.read(f.cursorKey)).pending.cursor, 10);
  t.mock.timers.tick(86400_000);
  await f.execute(prior);
  f.poll = (_url, init) => {
    assert.equal(f.known.size, 21);
    assert.equal(init.headers.get("if-none-match"), '"A"');
    f.validators.push('"A"');
    return arrivalFixture(22, true);
  };
  await scheduleDailyReading(f.env, new Date());
  await f.drain();
  assert.deepEqual(f.validators, [null, '"A"']);
  assert.equal(f.known.size, 22);
  assert.equal((await f.read(f.cursorKey)).etag, '"B"');
  assert.equal((await f.read(f.cursorKey)).pending, undefined);
});

test("the authoritative source can be withdrawn between batches; an incomplete receipt is not reusable", async t => {
  const f = await setupArrivals(t, 35);
  await f.execute(f.tasks.shift().body);
  f.arrivals = () => new Response(null, { status: 409 });
  await f.drain();
  const result = await f.read(f.cursorKey);
  assert.equal(result.finished.result.outcome, "inactive");
  assert.equal(result.etag, undefined);
  assert.equal(result.pending, undefined);
  assert.equal(f.known.size, 10);
  assert.equal(f.posts.length, 0);
});

test("a failed handoff and a missing private shard cannot masquerade as complete", async t => {
  const f = await setupArrivals(t, 11);
  const first = f.tasks.shift().body;
  const send = f.env.IMPORT_QUEUE.send;
  f.env.IMPORT_QUEUE.send = async () => { throw new Error("handoff_lost"); };
  await assert.rejects(f.execute(first), /handoff_lost/);
  f.env.IMPORT_QUEUE.send = send;
  const checkpoint = await f.read(f.cursorKey);
  assert.equal(checkpoint.pending.cursor, 10);
  const get = f.bucket.get;
  f.bucket.get = key => key.includes("/author-input/") ? null : get(key);
  await assert.rejects(f.execute(first), /invalid_author_input/);
  assert.deepEqual(await f.read(f.cursorKey), checkpoint);
  f.bucket.get = get;
  await Promise.all([f.execute(first), f.execute(first)]);
  assert.equal(f.known.size, 11);
  assert.equal(f.sent.length, 2);
  assert.equal((await f.read(f.cursorKey)).etag, '"A"');
  assert.equal(f.validators.length, 1);
});

test("directory aliases cannot revive a veto or collapse distinct authorized endpoints", async t => {
  const { mergeDiscoverSourceDirectories, normalizeDiscoverDirectoryFeedKey } = await import("../discover.ts");
  const { fetchDiscoverCatalogSourceStates } = await import("../discover-catalog-sync.ts");
  const { activeReadingSources } = await import("../reading-catalog.ts");
  const f = await setup(t, []);
  const row = (path,slug) => ({ ...f.directory, feed_url: "https://" + site + path, slug,
    kind:"publisher", adapter:"rss", source_category:"traditional_media", daily_candidate_budget:1 });
  const first = row("/CasePath","first"), other = row("/casepath","other");
  const alias = row("/CasePath/","alias");
  const deny = { ...alias, is_active:false, is_withdrawn:true };
  assert.equal(normalizeDiscoverDirectoryFeedKey(first.feed_url),normalizeDiscoverDirectoryFeedKey(alias.feed_url));
  assert.equal(normalizeDiscoverDirectoryFeedKey("https://" + site.toUpperCase() + "/CasePath#notes"),first.feed_url);
  assert.notEqual(normalizeDiscoverDirectoryFeedKey(first.feed_url),normalizeDiscoverDirectoryFeedKey(other.feed_url));
  assert.notEqual(normalizeDiscoverDirectoryFeedKey(first.feed_url + "?edition=a"),
    normalizeDiscoverDirectoryFeedKey(first.feed_url + "?edition=A"));
  for (const rows of [[first,other],[deny,first,other],[other,first,deny]]) {
    f.directoryRows = rows;
    const states = await fetchDiscoverCatalogSourceStates(f.env);
    const sources = mergeDiscoverSourceDirectories([],rows);
    const active = await activeReadingSources(f.env);
    assert.equal(states.size,2);
    const permitted = rows.length === 2;
    assert.equal(states.get(first.feed_url).is_active,permitted);
    assert.equal(states.get(other.feed_url).is_active,true);
    assert.equal(sources.length,2);
    const one = sources.find(s=>normalizeDiscoverDirectoryFeedKey(s.feedUrl)===first.feed_url);
    const two = sources.find(s=>s.feedUrl===other.feed_url);
    assert.notEqual(one.slug,two.slug);
    const bind = s=>readingDigest(JSON.stringify([normalizeDiscoverDirectoryFeedKey(s.feedUrl),s.domain,s.adapter]));
    assert.equal(active(article("first",{source_slug:one.slug,daily_feed_key:bind(one)})),permitted);
    assert.equal(active(article("other",{source_slug:two.slug,daily_feed_key:bind(two)})),true);
    assert.equal(active(article("alias",{source_slug:two.slug,daily_feed_key:bind(one)})),false);
    assert.equal(active(article("legacy",{source_slug:first.slug})),false);
  }
  const legacy = { domain:site, feedUrl:first.feed_url, slug:"embedded", qualityWeight:1, topics:[],
    kind:"publisher", typicalReadMinutes:5, adapter:"rss", isActive:false };
  assert.ok(mergeDiscoverSourceDirectories([legacy],[other]).every(s=>!s.isActive));
  assert.ok(mergeDiscoverSourceDirectories([{...legacy,isActive:true,adapter:"publication_index"}],[other])
    .every(s=>!s.isActive));
  assert.ok(mergeDiscoverSourceDirectories([{...legacy,isActive:true}],[deny]).every(s=>!s.isActive));
});

test("a reused slug cannot carry a sibling validator, title or approval", async t => {
  const f = await setup(t, []);
  const first = { ...f.directory, feed_url:"https://" + site + "/CasePath", adapter:"rss",
    kind:"publisher", source_category:"traditional_media", daily_candidate_budget:1 };
  const second = { ...first, feed_url:"https://" + site + "/casepath" };
  f.channels = [first,second];
  const validators = [];
  const old = {etag:'"prior"',platformChecked:true,lastModified:"Mon, 30 Nov 2026 08:00:00 GMT"};
  await f.bucket.put("discover/source-state/v1.json",JSON.stringify({journal:old}));
  f.poll = (url,init) => {
    const h = new Headers(init.headers);
    validators.push([h.get("if-none-match"),h.get("if-modified-since")]);
    if (url === second.feed_url) return new Response(null,{status:503});
    if (h.has("if-none-match")) return new Response(null,{status:304});
    const a = article("first");
    const xml = "<rss version='2.0'><channel><title>Journal</title><item><title>" + a.title +
      "</title><link>" + a.canonical_url + "</link><description>" + a.summary +
      "</description><pubDate>"+ new Date().toUTCString() + "</pubDate></item></channel></rss>";
    return new Response(xml, {headers:{etag:'"one"', "last-modified":old.lastModified, "content-type":"application/rss+xml"}});
  };
  const poll = (offset=0) => refreshDiscoverCatalog(f.env,undefined,undefined,{
    dailyRunDate:new Date(Date.parse(day)+offset*86400000).toISOString().slice(0,10),
  });
  f.directoryRows = [first];
  assert.equal((await poll()).items.length,1);
  assert.equal((await poll(1)).items.length,1);
  f.directoryRows = [second];
  const failed = await poll(2);
  assert.deepEqual(validators,[[null,null],['"one"',old.lastModified],[null,null]]);
  assert.deepEqual(failed.items,[]);
  assert.ok(failed.failed_sources.includes("journal"));
  // A separate state object may have been lost after the catalog was written.
  await f.bucket.delete("discover/source-state/v1.json");
  const missing = await poll(3);
  assert.deepEqual(validators.at(-1),[null,null]);
  assert.deepEqual(missing.items,[]);
  assert.ok(missing.failed_sources.includes("journal"));
});

for(const mode of ["steady","withdrawn","rebound","blocked","fragment"])test("daily acquisition binds the approved endpoint: "+mode,async t=>{
 const f=await setup(t,[]);
 f.env.DISCOVER_DAILY_AUTHOR_RSS="false";
 await f.bucket.delete([marker,DISCOVER_CATALOG_R2_KEY]);
 rssFixture(f);
 await scheduleDailyReading(f.env,clock());
 const i=f.tasks.findIndex(t=>t.body.kind==='discover_cycle');assert.ok(i>=0);
 const [{body}]=f.tasks.splice(i,1);
 await f.execute(body,1);
 const planned=await f.read(base+"selection.json");
 assert.equal(planned.items.length,2);
 assert.ok(f.tasks.some(t=>t.body.kind==="discover_acquire"));
 if(mode==="fragment")f.directory.feed_url+="#title";
 if(mode==="withdrawn")f.directory.is_withdrawn=true;
 if(mode==="rebound")f.directory.feed_url="https://"+site+"/Elsewhere";
 if(mode==="blocked")f.directory.is_active=false;
 await f.drain();
 const report=await f.read(base+"complete.json");
 const allowed=mode==="steady" || mode==="fragment";
 assert.equal(report.selected,2);
 if(allowed){
   const response=await handleDiscoverFeed(new Request("https://api.example/v1/discover/feed"),f.env,context);
   const feed=await response.json();
   assert.equal(feed.item_count,2);
   assert.ok(!JSON.stringify(feed).includes("daily_feed_key"));
   assert.ok(!JSON.stringify(feed).includes(planned.items[0].daily_feed_key));
 }
 assert.deepEqual([f.calls.length,f.posts.length,report.published.articles],allowed?[3,1,2]:[0,0,0]);
});
test("implicit origin entry: withdrawal while response pending",async t=>{
  const f=await setup(t,[]);
  await f.bucket.delete([marker,DISCOVER_CATALOG_R2_KEY]);
  f.env.DISCOVER_DAILY_AUTHOR_RSS="false";
  rssFixture(f);
  f.origin=(url)=>{f.directory.is_withdrawn=true;return new Response(html(true),{headers:{"content-type":"text/html"}})};
  await scheduleDailyReading(f.env,clock());
  await f.drain();
  const report=await f.read(base+"complete.json");
  assert.deepEqual([report.free.saved??0,f.calls.length,report.published.articles,f.posts.length],[0,1,0,0]);
});
test("the paid handoff does not inherit a replaced feed's same domain and slug",async t=>{
  const f=await setup(t,["free","render"]);
  const [{body}]=await startPaid(f);
  f.directory.feed_url="https://"+site+"/Elsewhere";
  const before=f.calls.length;
  await f.execute(body);
  await f.execute(cycle);
  assert.equal(f.calls.length,before);
  assert.equal(f.posts.length,0);
  const oldApproval=(await f.read(PUBLISHED_READING_KEY)).items;
  assert.equal(oldApproval.length,1); // a replacement is not explicit withdrawal of the old enrollment
  const read=await handleWebExtract(new Request("https://api.example/v1/extract",{method:"POST",
    body:JSON.stringify({context:"discover",url:oldApproval[0].canonical_url})}),f.env);
  assert.equal(read.status,200);
  assert.equal((await f.read(base+"complete.json")).recovery.eligibility_changed,1);
});

test("a failed enrollment lookup cannot authorise a request or permanently close its job",async t=>{
  const f=await setup(t,["free"]);
  const [{body}]=await startFree(f);
  f.unavailable=true;
  await assert.rejects(()=>f.execute(body),/reading_sources_unavailable/);
  assert.equal(f.calls.length+f.posts.length,0);
  f.unavailable=false;
  await f.execute(body,2);
  await f.execute(cycle);
  assert.equal(f.calls.length,1);
  assert.equal((await f.read(base+"complete.json")).published.articles,1);
});

test("no reconstructed grants for legacy rows without feed proof",async t=>{
  const f=await setup(t,["free"]);
  delete f.items[0].daily_feed_key;
  await f.save();
  await f.execute(cycle);
  await f.drain();
  assert.equal(f.calls.length+f.posts.length,0);
  assert.equal((await f.read(base+"complete.json")).published.articles,0);
});

test("historical picks must still have the same active catalog identity at execution",async t=>{
  const f=await setup(t,["free"]);
  f.history.priority.push(article("history",{published_at:"2020-03-04T00:00:00Z"}));
  const jobs=await startFree(f);
  assert.equal(jobs.length,2);
  f.history.priority=[];
  for(const {body} of jobs) await f.execute(body);
  await f.execute(cycle);
  assert.deepEqual(f.calls,[f.items[0].canonical_url]);
  assert.equal(f.posts.length,0);
  assert.equal((await f.read(base+"complete.json")).published.articles,1);
});

for(const step of ["redirect", "reservation", "confirm", "normal"])
test("every distinct outgoing acquisition rechecks the same enrollment: "+step,async t=>{
  const f=await setup(t,[step==="confirm"||step==="reservation"?"render":"free"]);
  if(step==="redirect" || step==="normal"){
    f.origin=url=>{
      if(!url.endsWith("/")){
        if(step==="redirect")f.directory.is_withdrawn=true;
        return new Response(null,{status:301,headers:{location:url+"/"}});
      }
      return new Response(html(true),{headers:{"content-type":"text/html"}});
    };
  }
  if(step==="reservation"){
    const put=f.bucket.put.bind(f.bucket);
    f.bucket.put=async (key,...rest)=>{
      const result=await put(key,...rest);
      if(key===plans+"reservations.json")f.directory.is_withdrawn=true;
      return result;
    };
  }
  if(step==="confirm"){
    f.scrape=url=>{
      f.directory.is_withdrawn=true;
      return Response.json({success:true,data:{metadata:{sourceURL:url,url,statusCode:200},rawHtml:html(true)}});
    };
  }
  await f.start();await f.drain();
  const report=await f.read(base+"complete.json");
  const expected={redirect:[1,0,0], reservation:[2,0,0], confirm:[2,1,0], normal:[2,0,1]};
  assert.deepEqual([f.calls.length,f.posts.length,report.published.articles],expected[step]);
  if(step==="reservation")assert.equal((await f.read(plans+"reservations.json")).length,1);
});

// Model the direct R2 binding, not an HTTP cache: a conditional miss
// returns metadata only. Report body bytes handed to the Worker, not a
// billed transfer estimate. Directory and RSS-only facts stay independent.
function measuredRawCatalog(f) {
  const stats={gets:0, bodies:0, metadata:0, bytes:0, lastSize:0};
  const get=f.bucket.get.bind(f.bucket);
  f.bucket.get=async(key,options)=>{
    const stored=await get(key,options);
    if(key!==DISCOVER_CATALOG_R2_KEY)return stored;
    stats.gets++;
    if(!stored)return null;
    const bytes=Buffer.from(await stored.text());
    const etag=createHash("md5").update(bytes).digest("hex");
    const version="upload-"+stored.etag;
    const meta={key,version,etag,httpEtag:'"'+etag+'"',size:bytes.length,uploaded:stored.uploaded};
    if(f.forceWeak)meta.httpEtag='W/"'+etag+'"';
    stats.lastSize=bytes.length;
    if(options?.onlyIf?.etagDoesNotMatch===etag){
      stats.metadata++;
      return f.onMetadata?f.onMetadata(meta):meta;
    }
    stats.bytes+=bytes.length;stats.bodies++;
    return {...stored,...meta};
  };
  return stats;
}

for(const mode of ["same","new-deny","directory-withdrawn","alias-veto","cross-labeled-alias","feed-only","expired",
  "missing","new-version","wrong-key","weak","missing-version","wrong-size","partial","failed",
  "bare-304","cached-directory","wrong-purpose","malformed-alias","unrecognized-version","weaker-origin"])
test("raw catalog gates the same job without reusing rights: "+mode,async t=>{
  const f=await setup(t,["free"]);
  const [{body}]=await startFree(f);
  if(mode==="expired"){
    f.snapshot.run_completed_at=new Date(Date.now()-READING_TTL+5000).toISOString();
    await f.save();
  }
  const stats=measuredRawCatalog(f);
  if(mode==="weaker-origin")f.forceWeak=true;
  let directoryCalls=0;
  const orig=globalThis.fetch;
  t.mock.method(globalThis,"fetch",(input,init)=>{
    if(!String(input).endsWith("/catalog/source-directory?purpose=acquisition"))return orig(input,init);
    directoryCalls++;
    assert.equal(init.cache,"no-store");
    assert.equal(init.redirect,"manual");
    assert.equal(init.headers["Cache-Control"],"no-store, no-cache");
    if(directoryCalls>1){
      if(mode==="bare-304")return new Response(null,{status:304});
      if(mode==="wrong-purpose")return Response.json({sources:[f.directory]});
      if(mode==="cached-directory")return Response.json({purpose:"acquisition",sources:[f.directory]},
        {headers:{"Age":"1","CF-Cache-Status":"HIT"}});
    }
    return orig(input,init);
  });
  f.origin=async()=>{
    if(mode==="new-deny"){
      f.items[0].jev_triage_action="suppress_from_discover";
      await f.save();
    }
    if(mode==="directory-withdrawn")f.directory.is_withdrawn=true;
    if(mode==="alias-veto" || mode==="malformed-alias" || mode==="cross-labeled-alias")f.directoryRows=[f.directory,{
      ...f.directory,feed_url:f.directory.feed_url+"#alias",slug:mode==="malformed-alias"?"":"veto",is_active:false,
      ...(mode==="cross-labeled-alias"?{domain:"different-label.invalid",is_withdrawn:true}:{})}];
    if(mode==="feed-only")await f.bucket.put("discover/rss-only/v1.json",JSON.stringify([site]));
    if(mode==="missing")await f.bucket.delete(DISCOVER_CATALOG_R2_KEY);
    if(mode==="new-version")await f.save(); // Same body / ETag, different upload.
    f.onMetadata=m=>{
      if(mode==="wrong-key")return {...m,key:"other"};
      if(mode==="weak")return {...m,httpEtag:"W/"+m.httpEtag};
      if(mode==="missing-version")return {...m,version:undefined};
      if(mode==="wrong-size")return {...m,size:m.size+1};
      if(mode==="partial")return {...m,range:{offset:0,length:2}};
      if(mode==="failed")throw new Error("metadata_unavailable");
      if(mode==="unrecognized-version")return {...m,version:" "};
      return m;
    };
    if(mode==="expired"){
      const later=Date.now()+6000;
      t.mock.method(Date,"now",()=>later);
    }
    return new Response(html(true),{headers:{"content-type":"text/html"}});
  };
  const denied=["directory-withdrawn","alias-veto","cross-labeled-alias","feed-only","new-deny"].includes(mode);
  const allowed=["same","weaker-origin"].includes(mode);
  if(denied || allowed)await f.execute(body);
  else await assert.rejects(f.execute(body),/reading_catalog_not_current|reading_sources_unavailable|metadata_unavailable/);
  assert.equal(f.calls.length,1);
  assert.equal(f.posts.length,0);
  assert.equal(!!await f.read(readingKey(f.items[0].canonical_url)),allowed);
  const bodies=mode==="new-deny" || mode==="weaker-origin"?2:1;
  assert.equal(stats.bodies,bodies);
  if(mode==="same" || mode==="weaker-origin"){
    assert.equal(stats.gets,2);
    assert.equal(directoryCalls,2);
    assert.equal(stats.bytes,bodies*stats.lastSize);
    assert.equal(stats.metadata,2-bodies);
  }
  if(mode==="alias-veto" || mode==="directory-withdrawn")assert.equal(stats.metadata,1);
});

test("an explicit administrator withdrawal reaches feed, Top Picks and direct reading without a sweep",async t=>{
  const f=await setup(t,["free","render"]);
  const measured=measuredRawCatalog(f);
  await f.start();await f.drain();
  await legacyAuthorityFixture(f);
  assert.ok(measured.metadata>0);
  existingDailyReader(t);
  async function result(){
    const req=path=>worker.fetch(new Request("https://local.invalid/v1/discover/"+path,{headers:dailyReader}),f.env,context);
    const home=await req("feed"), top=await req("sections/top_picks?limit=4");
    const link=await handleWebExtract(new Request("https://api.example/v1/extract",{method:"POST",body:JSON.stringify({
      context:"discover",url:f.items[0].canonical_url})}),f.env);
    return [home.status,(await home.json()).item_count,top.status,(await top.json()).cards.length,link.status];
  }
  assert.deepEqual(await result(),[200,2,200,2,200]);
  const before=[f.calls.length,f.posts.length];
  f.directoryRows=[f.directory,{...f.directory,feed_url:f.directory.feed_url+"#retired",slug:"retired",is_active:false}];
  await scheduleDailyReading(f.env,clock("06:00"));
  assert.deepEqual(await result(),[200,2,200,2,200]);
  await withdraw(f,f.items);
  assert.deepEqual(await result(),[200,0,200,0,404]);
  assert.deepEqual([f.calls.length,f.posts.length],before);
});

test("publisher receipt in scheduled collection: no 304 from old ETag, resume exact source, never assess the backlog", async t=>{
  const {publisherObserver,observeNext} = await import("../publisher-observations.ts");
  const f=await setup(t,[]);
  Object.assign(f.directory,{adapter:"rss",topics:["science"],kind:"publisher",daily_candidate_budget:10,source_category:"traditional_media"});
  const scope={source_id:"76b19564-3f2f-4d95-b262-2ac82092d7c3",domain:site,revision:readingDigest("journal-enrolled"),
    feed_url:f.directory.feed_url,display_scope:"metadata_and_excerpt"};
  const grant={scope,rssOnly:new Set()};
  const lastModified="Thu, 01 Oct 2026 12:00:00 GMT";
  const old={etag:'"A"',lastModified,platformChecked:true};
  await f.bucket.put("discover/source-state/v1.json",JSON.stringify({journal:old}));
  let state={current:0,receipt:old}, source;
  const shots=[], consumed=new Set();
  const owner={
    async load(s){if(s.feedUrl!==scope.feed_url)return null;source=s;return {grant,...state};},
    async stage(version,pending,chunks,dailyKey){
      assert.equal(version,state.current);assert.ok(!state.pending);
      state={current:version+1,pending,chunks};shots.push(structuredClone(state));
      if(consumed.has(dailyKey))return "metadata_only";
      consumed.add(dailyKey);return "sample";
    }
  };
  const requests=[];
  let revision="A", unchanged=false;
  const ids=Array.from({length:51},(_,i)=>"story-"+String(i).padStart(4,"0"));
  const wire=keys=>"<rss version='2.0'><channel><title>Journal</title>"+keys.map(key=>{
    const a=article(key);return "<item><title>"+a.title+"</title><link>"+a.canonical_url+"</link><description>"+
    a.summary+"</description><pubDate>Sun, 01 Oct 2023 12:00:00 GMT</pubDate></item>";
  }).join("")+"</channel></rss>";
  f.feed=init=>{
    const h=new Headers(init.headers);
    requests.push([h.get("if-none-match"),h.get("if-modified-since")]);
    if (unchanged || (revision==="A" && requests.at(-1).some(Boolean)))return new Response(null,{status:304});
    const keys=revision==="A"?ids:[...ids].reverse();
    return new Response(wire(keys),{headers:{etag:'"'+revision+'"',"last-modified":lastModified,"content-type":"application/rss+xml"}});
  };
  const refresh=()=>refreshDiscoverCatalog(f.env,undefined,undefined,{
    dailyRunDate:day,observer:publisherObserver(f.env,owner)
  });
  const result=await refresh();
  assert.deepEqual(requests,[[null,null]]);
  const legacyState = (await f.read("discover/source-state/v1.json"))?.journal;
  assert.equal(legacyState?.etag,undefined);
  assert.equal(legacyState?.lastModified,undefined);
  assert.equal(result.daily_candidate_count,10,JSON.stringify(result.failed_sources));
  assert.equal(state.pending.manifest.count,51);
  const assessed=()=>f.assessments.flatMap(s=>Object.values(s.articles).map(a=>a.title));
  assert.equal(assessed().length,10);
  const inbox=new Set();
  const hydrate=async(drop=false)=>{
    const {pending,chunks,current}=state;
    const receipt=await observeNext(f.env,source,grant,pending,chunks[pending.page],async raw=>{
      const {items}=JSON.parse(raw);
      items.forEach(x=>inbox.add(x.canonical_url));if(drop)throw Error("lost ACK");
      return {digest:readingDigest(raw),received:items.length,source_id:scope.source_id,revision:scope.revision};
    });
    assert.equal(state.current,current);
    if(receipt.kind==="advance")state={chunks,pending:receipt.pending,current:current+1};
    else {assert.equal(receipt.kind,"complete");state={receipt:receipt.receipt,current:current+1};}
  };
  await hydrate();
  await assert.rejects(hydrate(true));
  assert.equal(inbox.size,50);
  state=JSON.parse(JSON.stringify(state));
  revision="B";
  // No fetch or second ten-item assessment while a previous immutable body is pending.
  await refresh();
  assert.equal(requests.length,1);assert.equal(assessed().length,10);
  await hydrate();await hydrate();assert.equal(inbox.size,51);
  unchanged=true;
  await refresh();
  assert.deepEqual(requests.at(-1),[old.etag,old.lastModified]);assert.equal(assessed().length,10);
  unchanged=false;
  await refresh();
  assert.equal(shots.length,2);
  assert.deepEqual(shots[0].chunks,shots[1].chunks);
  assert.equal(state.pending.page,0);
  while(state.pending)await hydrate();
  assert.equal(inbox.size,51);
  assert.equal(assessed().length,10);assert.equal(new Set(assessed()).size,10);
  assert.equal(consumed.size,1);
  assert.equal(f.posts.length,0);
  assert.equal(f.calls.length,0);
  const outbox=await f.read("discover/pg_sync_outbox/"+encodeURIComponent("full:"+day)+".json");
  assert.equal(outbox.captured_items.length,10);
});

test("a full R2 response resumes only outstanding work and rechecks membership", async t => {
  const f = await setup(t, ["free"]);
  const first = f.items[0];
  for (let i = 1; i < 540; i++) {
    f.items.push({ ...first, id: randomUUID(), canonical_url: first.canonical_url + "-" + i });
  }
  f.snapshot.item_count = 540;
  await f.save();
  const jobs = await startFree(f);
  assert.equal(jobs.length, 540);
  const selection = f.bucket.store.get(base + "selection.json");
  const prior = new Map();
  for (const {body} of jobs.slice(0, 498)) {
    const key = base + "free/" + body.digest;
    prior.set(key, await f.bucket.put(key, "{}", { customMetadata: { outcome: "editorial_skip" } }));
  }
  const missing = jobs.slice(498).map(job => job.body.digest);
  for (const digest of missing) {
    await f.bucket.put(base + "claims/free-" + digest, "released", { customMetadata: { released: "true" } });
  }
  f.bucket.store.get(base + "claims/dispatch-free").uploaded = new Date(aged(1));
  // A refresh replaced the catalog during recovery. Never publish a withdrawn story.
  const withdrawn = f.items.find(item => readingDigest(item.canonical_url) === missing[0]).canonical_url;
  f.snapshot.items = f.items.filter(item => item.canonical_url !== withdrawn);
  f.snapshot.item_count = f.snapshot.items.length;
  await f.save();
  const object = f.bucket.store.get(DISCOVER_CATALOG_R2_KEY);
  const bytes = new TextEncoder().encode(await object.text());
  Object.assign(object, {
    range: { offset: 0, length: bytes.byteLength }, size: bytes.byteLength,
    arrayBuffer: async () => bytes.buffer,
  });
  const assessments = f.assessments.length;
  await scheduleDailyReading(f.env, clock("05:45"));
  await f.execute(f.tasks.shift().body);
  const dispatched = f.tasks.filter(x => x.body.kind === "discover_acquire");
  assert.deepEqual(dispatched.map(x => x.body.digest), missing);
  assert.ok(dispatched.every(x => x.body.stage === "free"));
  // A duplicate queue delivery for completed work must do nothing.
  await f.execute(jobs[0].body);
  assert.equal(f.calls.length, 0);
  await f.drain();
  await f.execute(cycle);
  const done = await f.read(base + "complete.json");
  assert.equal(done.free.editorial_skip, 498);
  assert.equal(done.free.saved, 41);
  assert.equal(done.free.eligibility_changed, 1);
  assert.equal(done.published.articles, 41);
  assert.equal(f.calls.length, 41);
  assert.equal(f.calls.includes(withdrawn), false);
  assert.equal(f.posts.length, 0);
  assert.equal(f.assessments.length, assessments);
  assert.equal(f.tasks.length, 0);
  assert.equal(f.bucket.store.get(base + "selection.json"), selection);
  for (const [key, receipt] of prior) assert.equal(f.bucket.store.get(key), receipt);
});

for (const mode of ["alone","offline","disabled","zero","transport","changed","revoked","expired","source","identifier","unbound","byline"]) {
  test("FR-020b independent eligibility: reused 320-day work vs later review "+mode,async t=>{
    const {scanCatalog}=await import("../reading-catalog.ts");
    const f=await setup(t,["suppressed"]);
    f.items[0].jev_triage_action="suppress_from_discover";await f.save();
    const a=article("approved-320",{published_at:aged(320)});
    const b=article("pending-311",{published_at:aged(311)});
    f.history.priority.push(a);
    const {items:[approved]}=await scanCatalog(f.env,"priority",{priority:"",archive:""},1);
    await assessCatalogBatch(f.env,[approved]);
    assert.ok(approved.jev_assessed);
    if(mode==="expired")approved.jev_assessed_at=aged(8);
    const yesterday=aged(1).slice(0,10);
    const previous={day:yesterday,cursors:{priority:"",archive:""},deferred:[]};
    await f.bucket.put(progressKey,JSON.stringify(previous));
    await f.bucket.put(dayRoot+yesterday+"/selection.json",JSON.stringify({day:yesterday,items:[approved]}));
    if(mode!=="alone")f.history.priority.push(b);
    f.cursor=b.id;
    const licensed=!["changed","revoked","expired","source","identifier","unbound","byline"].includes(mode);
    if(mode==="changed")a.title+=" (different headline)";
    if(mode==="byline")a.author_name="Changed author";
    if(mode==="unbound"){
      delete approved.catalog_source_id;
      await f.bucket.put(dayRoot+yesterday+"/selection.json",JSON.stringify({day:yesterday,items:[approved]}));
    }
    if(mode==="source")a.source_id=randomUUID();
    if(mode==="identifier")a.id=randomUUID();
    if(mode==="revoked")f.history.priority.shift();
    const count=f.assessments.length;
    if(mode==="zero")f.env.JEV_MONTHLY_BUDGET_USD="0";
    else if(mode==="transport")f.env.AI.run=async()=>{throw Error("offline fixture")};
    else if(mode==="disabled")f.env.COST_KILL_SWITCH="true";
    else delete f.env.AI;
    await f.execute(cycle);
    const selection=await f.read(base+"selection.json");
    assert.deepEqual(selection.items.map(i=>i.id),licensed?[a.id]:[]);
    assert.equal(selection.reused,Number(licensed));
    assert.equal(f.assessments.length,count);
    assert.equal(f.posts.length,0);
    if(mode!=="alone"){
      assert.equal(selection.cursors.priority,"");
      assert.ok(selection.qualification?.pending.includes(b.id));
      assert.equal(selection.qualification?.status,"pending");
    }
    if(!licensed)return;
    assert.equal(f.tasks.filter(task=>task.body.kind==="discover_acquire").length,1);
    await f.drain();
    assert.deepEqual((await f.read(PUBLISHED_READING_KEY)).items.map(x=>x.id),[a.id]);
    if(mode!=="alone"){
      assert.deepEqual(await f.read(base+"complete.json"),{
        day,schema:"qualification-hold-v1",complete:false,state:"qualification_pending",receipt:"released.json"
      });
      assert.deepEqual((await f.read(dayRoot+"qualification.json")).qualification.pending,[b.id]);
      const released=await f.read(base+"released.json");
      assert.equal(released.pending_qualification,1);
      assert.equal(released.published.articles,1);
      assert.deepEqual((await f.read(progressKey)).qualification.pending,[b.id]);
      await f.execute(cycle);
      assert.equal(f.assessments.length,count);
      assert.equal(f.tasks.length,0);
    }
  });
}

test("FR-020b independent eligibility: rotated recent head does not discard an unresolved ID or charge already qualified work",async t=>{
  const f=await setup(t,["free"]);
  const old=article("carried",{published_at:aged(320)});
  // This record is no longer on the ranked page, but is still current at PG.
  f.history.held=[old];
  const d=aged(1).slice(0,10);
  await f.bucket.put(progressKey,JSON.stringify({day:d,cursors:{priority:"",archive:""},deferred:[],
    qualification:{status:"pending",pending:[old.id]}}));
  const before=f.assessments.length;
  await f.execute(cycle);
  const selection=await f.read(base+"selection.json");
  assert.equal(selection.qualification.status,"complete");
  assert.deepEqual(selection.qualification.pending,[]);
  assert.equal(f.assessments.length,before+1);
  assert.ok(selection.items.some(i=>i.id===old.id));
  await f.drain();
  assert.equal((await f.read(base+"complete.json")).published.articles,2);
  await f.execute(cycle);
  assert.equal(f.assessments.length,before+1);
});

test("FR-020b independent eligibility: newer progress wins a delayed prior worker CAS",async t=>{
  const f=await setup(t,["free"]);
  const job=(await startFree(f))[0];
  await f.execute(job.body);
  const original=f.bucket.put.bind(f.bucket),newer={day:new Date(Date.now()+86400_000).toISOString().slice(0,10),
    cursors:{priority:randomUUID(),archive:""},deferred:[]};
  let injected=false;
  f.bucket.put=async(k,v,o)=>{
    if(k===progressKey&&!injected){injected=true;await original(k,JSON.stringify(newer));}
    return original(k,v,o);
  };
  await assert.rejects(f.execute(cycle),/progress_conflict/);
  assert.ok(injected);
  assert.deepEqual(await f.read(progressKey),newer);
  assert.equal(await f.read(base+"complete.json"),undefined);
});

test("FR-020b independent eligibility: lost selection ACK cannot duplicate provider dispatch",async t=>{
  const f=await setup(t,["free"]);
  const held=article("pending",{published_at:aged(21)});
  f.history.priority.push(held);
  const calls=f.assessments.length;
  const original=f.bucket.put.bind(f.bucket);
  let interrupted=false;
  f.bucket.put=async(k,v,o)=>{
    if(k===base+"selection.json"&&!interrupted){interrupted=true;throw Error("lost after assessment");}
    return original(k,v,o);
  };
  await assert.rejects(f.execute(cycle),/lost after assessment/);
  assert.equal(f.assessments.length,calls+1);
  f.bucket.store.get(base+"claims/select").uploaded=new Date(aged());
  await f.execute(cycle);
  assert.equal(f.assessments.length,calls+1);
  const selection=await f.read(base+"selection.json");
  assert.deepEqual(selection.qualification.pending,[held.id]);
  assert.deepEqual(selection.items.map(i=>i.canonical_url),[f.items[0].canonical_url]);
});

test("FR-020b independent eligibility: missing model never blanks or re-dates the only incumbent source",async t=>{
  const f=await setup(t,["suppressed"]);
  const incumbent=structuredClone({...f.snapshot,automated:true,generated_at:aged(.25)});
  await f.bucket.put(PUBLISHED_READING_KEY,JSON.stringify(incumbent));
  const prior=await f.bucket.get(PUBLISHED_READING_KEY);
  f.items[0].jev_triage_action="suppress_from_discover";
  await f.save();
  f.history.priority.push(article("later",{published_at:aged(34)}));
  delete f.env.AI;
  await f.execute(cycle);
  assert.equal((await f.bucket.get(PUBLISHED_READING_KEY)).etag,prior.etag);
  assert.deepEqual(await f.read(PUBLISHED_READING_KEY),incumbent);
  assert.equal((await f.read(base+"released.json")).published.held,true);
  assert.equal((await f.read(base+"complete.json")).complete,false);
  assert.equal(f.posts.length,0);
});

test("FR-020b pending review survives a legacy progress overwrite and does not restart provider charges",async t=>{
  const f=await setup(t,["free"]);
  const old=article("roll",{published_at:aged(320)});
  f.history.held=[old];
  const previous=aged(2).slice(0,10);
  await f.bucket.put(dayRoot+"qualification.json",JSON.stringify({
    day:previous,qualification:{status:"pending",pending:[old.id]}
  }));
  await f.bucket.put(progressKey,JSON.stringify({
    day:aged().slice(0,10),cursors:{priority:"",archive:""},deferred:[]
  }));
  const before=f.assessments.length;
  await f.execute(cycle);
  await f.drain();
  assert.equal((await f.read(base+"complete.json")).published.articles,2);
  assert.deepEqual((await f.read(dayRoot+"qualification.json")).qualification,{pending:[],status:"complete"});
  assert.equal(f.assessments.length,before+1);
});

test("FR-020b legacy progress replay publishes exactly the reviewed IDs and retains every unresolved ID", async t => {
  for (const count of [2, 12]) {
    for (const mode of ["complete", "lookup timeout", "partial answers", "lost selection"]) {
      await t.test(count + " IDs, " + mode, async sub => {
        const f = await setup(sub, ["free"]);
        const held = Array.from({ length: count }, (_, i) =>
          article(i ? "held-" + i : "render-held", { published_at: aged(320 + i) }));
        // These rows have left the ranked page. Verification returns each current row once, in a different order.
        f.history.held = held;
        const ids = held.map(item => item.id).reverse();
        await f.bucket.put(dayRoot + "qualification.json", JSON.stringify({
          day: aged(2).slice(0, 10), qualification: { status: "pending", pending: [ids[0], ...ids, ids[1]] },
        }));
        await f.bucket.put(progressKey, JSON.stringify({
          day: aged().slice(0, 10), cursors: { priority: "", archive: "" }, deferred: [],
        }));

        let unresolved = mode === "complete" ? [] : held;
        if (mode === "partial answers") {
          unresolved = held.filter((_, i) => i % 2 === 1);
          const classify = f.env.AI.run;
          f.env.AI.run = async (model, input) => {
            const reply = await classify(model, input);
            for (const [key, { title }] of Object.entries(input.state.articles)) {
              if (unresolved.some(item => item.title === title)) delete reply.answers[key + "_content_format"];
            }
            return reply;
          };
        }
        if (mode === "lost selection") {
          const put = f.bucket.put.bind(f.bucket);
          f.bucket.put = async (key, ...args) => {
            if (key === base + "selection.json") throw Error("lost selection after review");
            return put(key, ...args);
          };
          await assert.rejects(f.execute(cycle), /lost selection after review/);
          f.bucket.put = put;
          f.bucket.store.get(base + "claims/select").uploaded = new Date(aged());
        }
        f.verifyTimeout = mode === "lookup timeout";
        await f.execute(cycle);
        f.verifyTimeout = false;
        await f.drain();
        await f.execute(cycle);
        assert.equal(f.tasks.length, 0);

        const released = [...f.items, ...held.filter(item => !unresolved.includes(item))];
        const published = await f.read(PUBLISHED_READING_KEY);
        assert.deepEqual(published.items.map(item => item.id).sort(), released.map(item => item.id).sort());
        for (const key of [dayRoot + "qualification.json", progressKey]) {
          const { qualification } = await f.read(key);
          assert.equal(qualification.status, unresolved.length ? "pending" : "complete");
          assert.deepEqual(qualification.pending.sort(), unresolved.map(item => item.id).sort());
        }
        const assessed = f.assessments.flatMap(state => Object.values(state.articles).map(item => item.title));
        const expected = mode === "lookup timeout" ? f.items : [...f.items, ...held];
        assert.deepEqual(assessed.sort(), expected.map(item => item.title).sort());
        assert.deepEqual(f.posts, released.includes(held[0]) ? [held[0].canonical_url] : []);
      });
    }
  }
});

test("FR-020b stop-only sentinel precedes selector exposure, lost ACK resumes immutable staged work",async t=>{
  const f=await setup(t,["free"]);
  const old=article("offline",{published_at:aged(320)});
  f.history.archive.push(old);
  delete f.env.AI;
  let lost=false;
  const write=f.bucket.put.bind(f.bucket);
  f.bucket.put=async(k,v,o)=>{
    const result=await write(k,v,o);
    if(k===base+"complete.json"&&!lost){
      assert.equal(await f.read(base+"selection.json"),undefined);
      assert.deepEqual((await f.read(dayRoot+"qualification.json")).qualification.pending,[old.id]);
      lost=true;throw Error("sentinel ack lost");
    }
    return result;
  };
  await assert.rejects(f.execute(cycle),/sentinel ack lost/);
  const stop=await f.read(base+"complete.json");
  assert.equal(stop.complete,false);
  assert.equal(stop.completed_at,undefined);
  assert.equal(stop.published,undefined);
  assert.equal((await f.read(base+"released.json")),undefined);
  f.bucket.store.get(base+"claims/select").uploaded=new Date(aged());
  await f.execute(cycle);await f.drain();
  assert.equal((await f.read(base+"released.json")).published.articles,1);
  assert.deepEqual(await f.read(base+"complete.json"),stop);
  const before=f.calls.length;
  await scheduleDailyReading(f.env,clock("05:15"));await f.execute(cycle);
  assert.equal(f.calls.length,before);
  assert.equal(f.tasks.length,0);
});

test("known extraction handoff is not a metadata hold and cannot dispatch a body job",async t=>{
  const f=await setup(t,["control"]);
  f.items[0].jev_triage_action="suppress_from_discover";
  await f.save();
  f.env.EXTRACTION_DOMAIN_BLOCKLIST="blocked.example.org";
  const host="www.economist.com";
  const catalogSourceID=randomUUID();
  const item=article("metadata-policy",{
    canonical_url:"https://"+host+"/articles/synthetic-metadata-policy",
    source_domain:"economist.com",source_name:"Bare metadata fixture",
    // The Django wire format uses source_id; fromRow maps it to catalog_source_id.
    source_id:catalogSourceID,published_at:aged(320),
  });
  const ownerHeld=article("owner-held-policy",{
    canonical_url:"https://www.wsj.com/articles/synthetic-owner-held",
    source_domain:"wsj.com",source_name:"Owner held fixture",
    source_id:randomUUID(),published_at:aged(320),
  });
  const adminBlocked=article("admin-blocked-policy",{
    canonical_url:"https://blocked.example.org/articles/synthetic-admin-blocked",
    source_domain:"blocked.example.org",source_name:"Admin blocklisted fixture",
    source_id:randomUUID(),published_at:aged(320),
  });
  f.history.priority.push(item,ownerHeld,adminBlocked);
  f.syntheticOrigins=new Set([host]);
  f.origin=url=>{
    assert.equal(url,item.canonical_url);
    return new Response(html(false),{headers:{"content-type":"text/html"}});
  };
  let persisted=0;
  f.feedback=data=>{
    assert.equal(data.items.length,1);
    assert.equal(data.items[0].canonical_url,item.canonical_url);
    assert.equal(data.items[0].source_slug,"catalog-"+catalogSourceID);
    assert.equal(data.items[0].markdown_body,undefined);
    persisted++;
    return Response.json({ok:true,sync_key:data.sync_key,items_upserted:1,blocked_items:0,skipped_items:0});
  };
  await f.execute({kind:"discover_cycle",day});
  const sel=await f.read(base+"selection.json");
  // Owner-paywall (wsj.com) and admin-blocklisted domains are excluded before selection
  // and cannot dispatch body jobs; non-owner-held economist.com passes metadata & factual checks.
  assert.deepEqual(sel.items.map(i=>[i.id,i.catalog_source_id,i.canonical_url]),
    [[item.id,catalogSourceID,item.canonical_url]]);
  assert.equal(f.assessments.length,2);
  await f.drain();
  assert.equal(persisted,1);
  assert.deepEqual(f.calls,[item.canonical_url]);
  assert.equal(f.posts.length,0);
  const completed=await f.read(base+"complete.json");
  assert.equal(completed.selected,1);
  assert.equal(completed.free.declared_paid,1);
  assert.equal(completed.published.articles,0);
});

const projection = {kind:"discover_publish",day};
async function priorPool(t,n) {
  const f=await setup(t,Array.from({length:n},(_,i)=>"retained-"+i));
  for(const task of await startFree(f))await f.execute(task.body);
  await f.execute(cycle);
  const prior=await f.read(PUBLISHED_READING_KEY);
  assert.equal(prior.items.length,n);
  // Retain body/review timestamps, but roll both parts of the same synthetic
  // publication epoch; a mismatched current slate must fail closed.
  prior.daily_run_date=aged(1).slice(0,10);
  prior.recommendations.day=prior.daily_run_date;
  return {prior,f};
}
async function nextPool(t,from,n) {
  const f=await setup(t,Array.from({length:n},(_,i)=>"new-"+i));
  for (const row of from.prior.items) {
    const k=readingKey(row.canonical_url);
    f.bucket.store.set(k,from.f.bucket.store.get(k));
  }
  await f.bucket.put(PUBLISHED_READING_KEY,JSON.stringify(from.prior));
  return f;
}

for (const [older, added] of [[3, 1], [4, 7], [17, 2], [50, 51], [263, 72]]) {
  test(`one pool: ${older} previous bodies + ${added} approvals retain missing/old bodies and exclude explicit withdrawals`, async t=>{
    const retained = older - 1;
    const expected = retained + added;
    const from=await priorPool(t,older);
    const f=await nextPool(t,from,added);
    const [a,b,c]=from.prior.items;
    await withdraw(f,[c]);
    await f.bucket.delete(readingKey(a.canonical_url));
    f.bucket.store.get(readingKey(b.canonical_url)).uploaded=new Date(aged(3));
    const additions = f.items.map(item => item.canonical_url);
    assert.equal(additions.length, added);
    f.items.push({...c,jev_triage_action:"suppress_from_discover"});
    await f.save();
    const jobs=await startFree(f);
    assert.equal(jobs.length,added);
    for(const job of jobs) await f.execute(job.body);
    assert.deepEqual(f.tasks.map(v=>v.body.kind),["discover_publish"]);
    await f.drain();
    await f.execute(cycle);
    const pool=await f.read(PUBLISHED_READING_KEY);
    const receipt=await f.read(base+"complete.json");
    const urls=new Set(pool.items.map(i=>i.canonical_url));
    assert.equal(pool.item_count,expected);
    assert.equal(urls.size,expected);
    assert.equal(receipt.published.articles,added);
    assert.equal(receipt.published.retained_articles,retained);
    assert.equal(receipt.published.pool_articles,expected);
    assert.ok(additions.every(url => urls.has(url)));
    assert.ok(from.prior.items.slice(3).every(i=>urls.has(i.canonical_url)));
    assert.ok([a,b].every(i=>urls.has(i.canonical_url)));
    assert.equal(urls.has(c.canonical_url),false);
    assert.deepEqual(pool.withdrawn_article_digests,[readingDigest(c.canonical_url)]);
    assert.equal(f.calls.length,added);
    assert.equal(f.posts.length,0);
    const before=await f.bucket.get(PUBLISHED_READING_KEY);
    await f.execute(projection);
    assert.equal(await f.bucket.get(PUBLISHED_READING_KEY),before);
    f.directory.is_withdrawn=true;
    await scheduleDailyReading(f.env,clock("06:00"));
    assert.equal((await f.read(PUBLISHED_READING_KEY)).item_count,expected);
    await withdraw(f,pool.items);
    assert.equal((await f.read(PUBLISHED_READING_KEY)).item_count,0);
  });
}

test("one pool: 498 of 540 receipts become readable before the pending 42, no provider or false completion",async t=>{
  const f=await setup(t,Array.from({length:540},(_,i)=>"approved-"+i));
  const jobs=await startFree(f);
  assert.equal(jobs.length,540);
  for(const job of jobs.slice(0,498))await f.execute(job.body);
  const [wake]=f.tasks.splice(0);
  assert.deepEqual(wake.body,projection);
  const counts=[f.calls.length,f.assessments.length,f.posts.length];
  await f.execute(wake.body);
  assert.equal((await f.read(PUBLISHED_READING_KEY)).item_count,498);
  assert.equal(await f.read(base+"complete.json"),undefined);
  assert.equal(await f.read(base+"recovery.json"),undefined);
  assert.equal(await f.read(progressKey),undefined);
  assert.deepEqual([f.calls.length,f.assessments.length,f.posts.length],counts);
  for(const job of jobs.slice(498))await f.execute(job.body);
  assert.deepEqual(f.tasks.map(x=>x.body),[projection]);
  await f.drain();
  assert.equal((await f.read(PUBLISHED_READING_KEY)).item_count,540);
  await f.execute(cycle);
  assert.equal((await f.read(base+"complete.json")).published.articles,540);
  assert.equal(f.calls.length,540);
  assert.equal(f.posts.length,0);
});

test("one pool: a disjoint addition skips six repeats and stale projection loses CAS",async t=>{
  const from=await priorPool(t,6);
  const f=await nextPool(t,from,1);
  f.items.push(...from.f.items);
  await f.save();
  const jobs=await startFree(f);
  const incoming=jobs.find(j=>j.body.digest===readingDigest(f.items[0].canonical_url));
  await f.execute(incoming.body);
  await f.execute(projection);
  assert.equal((await f.read(PUBLISHED_READING_KEY)).item_count,7);
  assert.equal(await f.read(base+"complete.json"),undefined);
  const original=f.bucket.get.bind(f.bucket);
  let raced=false;
  f.bucket.get=async options=>{
    if(!raced&&options===DISCOVER_CATALOG_R2_KEY){
      raced=true;
      const head=await f.read(PUBLISHED_READING_KEY);
      await f.bucket.put(PUBLISHED_READING_KEY,JSON.stringify({...head,concurrent:true}));
    }
    return original(options);
  };
  await assert.rejects(()=>f.execute(projection),/publication_changed/);
  assert.equal((await f.read(PUBLISHED_READING_KEY)).concurrent,true);
  await f.execute({...projection,day:aged(1).slice(0,10)});
  assert.equal((await f.read(PUBLISHED_READING_KEY)).concurrent,true);
  assert.equal(f.calls.length,1);
});

test("one pool: repeated canonical URL with a pending alternate review never replaces the original approved tuple",async t=>{
  const from=await priorPool(t,6);
  const f=await nextPool(t,from,0);
  const [original,neighbor]=from.f.items;
  const pending={...original,id:randomUUID(),title:"Updated evidence about the geometry of the solar system"};
  await assessCatalogBatch(f.env,[pending]);
  assert.notEqual(pending.jev_evidence_hash,original.jev_evidence_hash);
  f.items.push(pending,neighbor);
  f.snapshot.item_count=f.items.length;
  await f.save();
  const jobs=await startFree(f);
  assert.deepEqual(jobs,[]);
  assert.deepEqual((await f.read(base+"selection.json")).items,[]);
  const proof=await f.bucket.get(readingKey(original.canonical_url));
  const tuple=i=>[i.canonical_url,i.id,i.title,i.source_slug,i.source_domain,i.daily_feed_key,
    i.jev_evidence_hash,i.jev_assessed_at,i.jev_intel_version,i.jev_triage_action];
  const assertOriginal=async()=>{
    const pool=await f.read(PUBLISHED_READING_KEY);
    assert.equal(pool.item_count,6);
    assert.equal(new Set(pool.items.map(i=>i.canonical_url)).size,6);
    assert.deepEqual(tuple(pool.items.find(i=>i.canonical_url===original.canonical_url)),tuple(original));
    assert.equal(await f.bucket.get(readingKey(original.canonical_url)),proof);
  };
  await assertOriginal();
  await f.execute(cycle);
  await assertOriginal();
  const receipt=await f.read(base+"complete.json");
  assert.deepEqual(receipt.free,{});
  assert.equal(receipt.published.articles,0);
  assert.equal(receipt.published.retained_articles,6);
  assert.equal(f.posts.length+f.calls.length,0);
});

test("a source directory change cannot revoke an approved hit without an administrator withdrawal",async t=>{
  const f=await setup(t,["open","other"]);
  await f.start();
  await f.drain();
  const previous=await f.read(PUBLISHED_READING_KEY);
  assert.equal(previous.items.length,2);
  const url=previous.items[0].canonical_url;
  const open=()=>handleWebExtract(new Request("https://api.example/v1/extract",{
    method:"POST",body:JSON.stringify({url,context:"discover"}),
  }),f.env);
  const count=()=>[f.calls.length,f.posts.length,f.assessments.length];
  const baseline=count();
  assert.equal((await open()).status,200);
  f.directory.is_withdrawn=true;
  assert.equal((await open()).status,200);
  const home=await handleDiscoverFeed(new Request("https://api.example/v1/discover/feed"),f.env,context);
  assert.equal(home.status,200);
  assert.equal((await home.json()).item_count,2,"source changes do not alter published membership");
  f.directory.is_withdrawn=false;
  const feed=f.directory.feed_url;
  f.directory.feed_url=feed+"-repointed";
  assert.equal((await open()).status,200);
  f.directory.feed_url=feed;
  assert.equal((await open()).status,200);
  assert.deepEqual(await f.read(PUBLISHED_READING_KEY),previous);
  assert.deepEqual(count(),baseline);
});

test("rolling raw intake and directory outages cannot change either published lane",async t=>{
  const f=await setup(t,["daily-one"]);
  f.history.archive.push(article("inside-pg",{published_at:"2020-03-04T00:00:00Z"}));
  await f.start();
  await f.drain();
  const previous=await legacyAuthorityFixture(f);
  const daily=previous.items.find(i=>!i.catalog_source_id);
  const imported=previous.items.find(i=>i.catalog_source_id);
  assert.equal(previous.items.length,2);
  assert.ok(daily && imported && daily.daily_feed_key);
  const open=async item=>(await handleWebExtract(new Request("https://api.example/v1/extract",{
    method:"POST",body:JSON.stringify({url:item.canonical_url,context:"discover"}),
  }),f.env)).status;
  existingDailyReader(t);
  const display=async(expected,sectionExpected=expected)=>{
    for(const path of ["feed","sections/top_picks?limit=8"]){
      const expectedRows=path==="feed"?expected:sectionExpected;
      const response=await worker.fetch(new Request("https://api.example/v1/discover/"+path,{headers:dailyReader}),f.env,context);
      if(!expectedRows){
        assert.equal(response.status,503);
        continue;
      }
      assert.equal(response.status,200);
      const data=await response.json();
      const rows=data.sections?.flatMap(s=>s.cards)??data.cards;
      assert.deepEqual([...new Set(rows.map(r=>r.canonical_url))].sort(),expectedRows.map(r=>r.canonical_url).sort());
    }
  };
  await display([daily,imported]);
  const count=()=>[f.calls.length,f.posts.length,f.assessments.length];
  const baseline=count();
  const signed=async (done,expected)=>{
    const response=await handleDiscoverFeed(new Request("https://api.example/v1/discover/feed?user_id=fixture-sparse",{
      headers:{Authorization:"Bearer synthetic-only","X-ReaderPod-Discover-Scan":"start"},
    }),f.env,undefined,async window=>{
      const keys=window.split(",");
      assert.equal(keys.length,2);
      const hidden=done.map(i=>keys.indexOf(readingDigest(i.canonical_url)));
      assert.ok(hidden.every(i=>i>=0));
      return Response.json({sections:[]},{headers:{
        "X-ReaderPod-Discover-Policy":"completed-v3",
        "X-ReaderPod-Discover-Completed-V3":hidden.join(",")||"-",
      }});
    });
    assert.equal(response.headers.get("Cache-Control"),"private, no-store");
    assert.equal(response.headers.get("Vary"),"Authorization");
    const data=await response.json();
    if(!expected){
      assert.equal(response.status,503);
      assert.deepEqual(data,{code:"discover_selection_unavailable"});
      return;
    }
    assert.equal(response.status,200);
    assert.equal(data.home_scan.state,"end");
    assert.deepEqual([...new Set(data.sections.flatMap(s=>s.cards).map(c=>c.canonical_url))].sort(),
      expected.map(r=>r.canonical_url).sort());
  };
  await signed([imported],[daily]);
  const previousDay=f.snapshot.daily_run_date;
  f.snapshot.daily_run_date=new Date(Date.now()+86400_000).toISOString().slice(0,10);
  await f.save();
  await display([daily,imported]);
  await f.bucket.delete(discoverCatalogWitnessKey(previousDay));
  const requests = f.pages.length;
  for (const fail of [false,true]) {
    f.directory.is_withdrawn = fail;
    f.verifyDown = fail;
    await display([daily,imported]);
    await signed([],[daily,imported]);
    await signed([imported],[daily]);
    await signed([daily,imported],[]);
    assert.equal(await open(daily),200);
    assert.equal(await open(imported),200);
  }
  assert.equal(f.pages.length,requests,"neither public lane asks for a second decision");
  assert.deepEqual(await f.read(PUBLISHED_READING_KEY),previous);
  assert.deepEqual(count(),baseline);
});

for (const scope of ["guest Edge","signed Edge","signed PG"])
test("Section continuation honors the examined page's authority: " + scope, async t=>{
  const f=await setup(t,["first-one","first-two","old-daily"]);
  f.items[2].published_at="2021-03-04T00:00:00Z";
  await f.save();
  const pg=article("old-imported",{published_at:"2020-03-04T00:00:00Z"});
  f.history.archive.push(pg);
  await f.start();
  await f.drain();
  const release=await legacyAuthorityFixture(f);
  assert.equal(release.items.length,4);
  const qualified=release.items.find(i=>i.catalog_source_id && i.canonical_url===pg.canonical_url);
  assert.ok(qualified);
  const ordered=buildSectionItems("top_picks",release.items,{
    nowMs:Date.now(),preferredTopics:new Set(),profile:null,
  }).map(row=>row.item);
  assert.deepEqual(new Set(ordered.slice(2).map(i=>i.canonical_url)),
    new Set([f.items[2].canonical_url,pg.canonical_url]),"last page contains both authorities");
  const policy={"X-ReaderPod-Discover-Policy":"completed-v3"};
  const pgCursor="pg.1.0123456789abcdef01234567.2";
  const slug=scope==="signed PG"?"for_you":"top_picks";
  const auth=scope==="guest Edge"?{}:{Authorization:"Bearer fixture-read"};
  try {
    setClerkJwtVerifierForTests(async token=>({ok:token==="fixture-read",sub:"owner_fixture"}));
    setContainerFetchForTests(async req=>{
      const proof=existingOwnerReceipt(req,dailyReader.Authorization);
      if (proof) return proof;
      const endpoint=new URL(req.url);
      if(scope==="signed Edge"){
        assert.equal(endpoint.pathname,"/v1/discover/sections/top_picks");
        assert.equal(req.headers.get("X-ReaderPod-Discover-Projection"),"completed");
        return new Response(null,{status:204,headers:{...policy,"X-ReaderPod-Discover-Completed-V3":"-"}});
      }
      assert.equal(scope,"signed PG");
      assert.equal(endpoint.pathname,"/v1/discover/sections/for_you");
      const continuing=endpoint.searchParams.get("cursor");
      assert.ok(!continuing||continuing===pgCursor);
      return Response.json({cards:continuing?ordered.slice(2):ordered.slice(0,2),
        next_cursor:continuing?null:pgCursor},{headers:policy});
    });
    const visit=cursor=>worker.fetch(new Request("https://api.example/v1/discover/sections/"+slug+"?limit=2"+
      (cursor?"&cursor="+encodeURIComponent(cursor):""),{headers:auth}),f.env,context);
    const first=await visit();
    if(scope==="guest Edge") {
      assert.equal(first.status,401);
      assert.equal(first.headers.get("Cache-Control"),"private, no-store");
      return;
    }
    assert.equal(first.status,200);
    const prefix=await first.json();
    assert.equal(prefix.cards.length,2);
    const cursor=prefix.next_cursor;
    assert.ok(cursor);
    const complete=async expected=>{
      const response=await visit(cursor);
      assert.equal(response.status,200);
      const body=await response.json();
      assert.equal(body.next_cursor,null);
      if(scope!=="guest Edge")assert.equal(body.continuation_state,"end");
      const current=body.cards.map(c=>c.canonical_url);
      assert.deepEqual(new Set(current),new Set(expected));
      assert.equal(new Set([...prefix.cards.map(c=>c.canonical_url),...current]).size,2+expected.length);
    };
    const calls = f.pages.length;
    for (const failure of ["verifyTimeout", "verifyDown", "verifyDown", "verifyTimeout"]) {
      f[failure] = true;
      await complete([f.items[2].canonical_url,pg.canonical_url]);
      f[failure] = false;
    }
    f.history.archive.length=0;
    await complete([f.items[2].canonical_url,pg.canonical_url]);
    assert.equal(f.pages.length,calls);
  } finally {
    setClerkJwtVerifierForTests(null);
    setContainerFetchForTests(null);
  }
});

for (const signed of [false,true])
test("Related uses the stored publication during candidate outages: signed=" + signed, async t=>{
  const f=await setup(t,["related-daily"]);
  const pg=article("related-imported",{published_at:"2020-03-04T00:00:00Z"});
  f.history.archive.push(pg);
  await f.start();
  await f.drain();
  const release=await f.read(PUBLISHED_READING_KEY);
  assert.deepEqual(new Set(release.items.map(i=>i.canonical_url)),new Set([f.items[0].canonical_url,pg.canonical_url]));
  const visit=()=>worker.fetch(new Request("https://api.example/v1/discover/related?topics=science&limit=6",{
    headers:signed?{Authorization:"Bearer fixture-read"}:{},
  }),f.env,context);
  const choose=async expected=>{
    const response=await visit();
    assert.equal(response.status,200);
    const {cards}=await response.json();
    assert.deepEqual(new Set(cards.map(c=>c.canonical_url)),new Set(expected));
  };
  try {
    setClerkJwtVerifierForTests(async token=>({ok:token==="fixture-read",sub:"owner_fixture"}));
    setContainerFetchForTests(async req=>{
      const proof=existingOwnerReceipt(req,dailyReader.Authorization);
      if (proof) return proof;
      assert.equal(new URL(req.url).pathname,"/v1/discover/related");
      return Response.json({cards:release.items},{headers:{"X-ReaderPod-Discover-Policy":"completed-v3"}});
    });
    if(!signed) {
      const denied=await visit();
      assert.equal(denied.status,401);
      assert.equal(denied.headers.get("Cache-Control"),"private, no-store");
      return;
    }
    await choose([f.items[0].canonical_url,pg.canonical_url]);
    const calls = f.pages.length;
    f.verifyTimeout=true;
    await choose([f.items[0].canonical_url,pg.canonical_url]);
    f.verifyTimeout=false;
    f.history.archive.length=0;
    await choose([f.items[0].canonical_url,pg.canonical_url]);
    await withdraw(f,[pg]);
    await choose([f.items[0].canonical_url]);
    assert.equal(f.pages.length,calls);
  } finally {
    setClerkJwtVerifierForTests(null);
    setContainerFetchForTests(null);
  }
});

test("temporary source pauses leave the original edition available until explicit withdrawal",async t=>{
  const f=await setup(t,["free","render"]);
  const measured=measuredRawCatalog(f);
  await f.start();await f.drain();
  await legacyAuthorityFixture(f);
  assert.ok(measured.metadata>0);
  existingDailyReader(t);
  async function result(){
    const req=path=>worker.fetch(new Request("https://local.invalid/v1/discover/"+path,{headers:dailyReader}),f.env,context);
    const home=await req("feed"), top=await req("sections/top_picks?limit=4");
    const link=await handleWebExtract(new Request("https://api.example/v1/extract",{method:"POST",body:JSON.stringify({
      context:"discover",url:f.items[0].canonical_url})}),f.env);
    return [home.status,(await home.json()).item_count,top.status,(await top.json()).cards.length,link.status];
  }
  assert.deepEqual(await result(),[200,2,200,2,200]);
  const before=[f.calls.length,f.posts.length];
  f.directory.is_active=false;
  assert.deepEqual(await result(),[200,2,200,2,200]);
  f.directory.is_active=true;
  assert.deepEqual(await result(),[200,2,200,2,200]);
  f.directory.is_active=false;
  await scheduleDailyReading(f.env,clock("06:00"));
  assert.deepEqual(await result(),[200,2,200,2,200]);
  f.directory.is_active=true;
  assert.deepEqual(await result(),[200,2,200,2,200]);
  f.directory.is_withdrawn=true;
  await withdraw(f,f.items);
  await scheduleDailyReading(f.env,clock("07:00"));
  assert.deepEqual(await result(),[200,0,200,0,404]);
  f.directory.is_withdrawn=false;
  assert.deepEqual(await result(),[200,0,200,0,404], "verified withdrawal actually removes old approval");
  assert.deepEqual([f.calls.length,f.posts.length],before);
});

test("single quarter-hour schedule owns 05:00 collection and Inbox during old-trigger propagation",async t=>{
  const f=await setup(t,["free"]);
  const inbox=[];
  f.env.RSS_QUEUE={send:async message=>inbox.push(message)};
  const scheduledTime=clock().getTime();
  await Promise.all(["0 5 * * *","*/15 * * * *"].map(cron=>worker.scheduled({scheduledTime,cron},f.env,context)));
  assert.deepEqual(f.tasks.filter(entry=>entry.body.kind==="discover_cycle").map(entry=>entry.body),[
    {kind:"discover_cycle",day},
  ]);
  assert.deepEqual(inbox,[{
    kind:"poll_due_feeds",triggeredAt:clock().toISOString(),idempotencyKey:"cron-rss-due-"+clock().toISOString().slice(0,16),
  }]);
  assert.equal(f.calls.length,0);
});

test("quarter-hour scheduler preserves old automatic-off 05:00 supply and does not collect at 05:15",async t=>{
  const f=await setup(t,[]);
  const inbox=[];
  f.env.DISCOVER_AUTOMATIC_READING="false";
  f.env.RSS_QUEUE={send:async message=>inbox.push(message)};
  await f.bucket.delete([marker,DISCOVER_CATALOG_R2_KEY]);
  const originRuns=rssFixture(f);
  await worker.scheduled({scheduledTime:clock("05:15").getTime(),cron:"*/15 * * * *"},f.env,context);
  assert.equal(originRuns(),0);
  await worker.scheduled({scheduledTime:clock().getTime(),cron:"*/15 * * * *"},f.env,context);
  assert.equal(originRuns(),1);
  assert.equal((await f.read(marker)).item_count,2);
  assert.equal(f.tasks.filter(entry=>entry.body.kind==="discover_cycle").length,0);
  assert.equal(inbox.length,2);
});

test("completed days never sweep articles at :00, never republish, and poll Inbox on both ticks",async t=>{
  const f=await setup(t,["free"]);
  const inbox=[];
  f.env.RSS_QUEUE={send:async message=>inbox.push(message)};
  await f.start();await f.drain();
  const edition=await f.read(base+"complete.json");
  const article=f.items[0];
  assert.equal((await readingFilter(f.env))(article),true);
  f.directory.is_active=false;
  f.directory.is_withdrawn=true;
  await worker.scheduled({scheduledTime:clock("06:00").getTime(),cron:"*/15 * * * *"},f.env,context);
  assert.equal((await readingFilter(f.env))(article),true);
  await worker.scheduled({scheduledTime:clock("06:15").getTime(),cron:"*/15 * * * *"},f.env,context);
  assert.deepEqual(await f.read(base+"complete.json"),edition);
  assert.equal(f.tasks.filter(entry=>entry.body.kind==="discover_cycle").length,0);
  assert.deepEqual(inbox.map(message=>message.triggeredAt),[clock("06:00").toISOString(),clock("06:15").toISOString()]);
});

test("05:00 Inbox is enqueued even while legacy Discover is still waiting for a publisher",async t=>{
  const f=await setup(t,[]);
  let entered,release;
  const enteredPublisher=new Promise(resolve=>{entered=resolve;});
  const publisherGate=new Promise(resolve=>{release=resolve;});
  const inbox=[];
  f.env.DISCOVER_AUTOMATIC_READING="false";
  f.env.RSS_QUEUE={send:async message=>inbox.push(message)};
  await f.bucket.delete([marker,DISCOVER_CATALOG_R2_KEY]);
  const originRuns=rssFixture(f);
  const rss=f.feed;
  f.feed=async()=>{entered(); await publisherGate;return rss();};
  const run=worker.scheduled({scheduledTime:clock().getTime(),cron:"*/15 * * * *"},f.env,context);
  try {
    await enteredPublisher;
    assert.deepEqual(inbox.map(message=>message.kind),["poll_due_feeds"]);
    assert.equal(originRuns(),0);
  } finally {
    release();
    await run;
  }
  assert.equal(originRuns(),1);
  assert.equal(inbox.length,1);
});

test("an Inbox queue failure remains visible without stopping the scheduled Discover cycle",async t=>{
  const f=await setup(t,["free"]);
  const expected=new Error("synthetic Inbox enqueue failure");
  f.env.RSS_QUEUE={send:async()=>{throw expected;}};
  await assert.rejects(worker.scheduled({scheduledTime:clock().getTime(),cron:"*/15 * * * *"},f.env,context),
    error=>error===expected);
  assert.deepEqual(f.tasks.filter(entry=>entry.body.kind==="discover_cycle").map(entry=>entry.body),[
    {kind:"discover_cycle",day},
  ]);
});

for (const count of [51,751]) test(`ordinary complete intake preserves all ${count} distinct articles before accepting next day's validator`,async t=>{
  const f=await setup(t,[]);
  f.env.AI=undefined;
  const source={slug:"bounded",domain:"bounded.example.org",feedUrl:"https://bounded.example.org/rss",
    adapter:"rss",name:"Synthetic bounded source",topics:["science"],kind:"publisher",isActive:true,
    qualityWeight:0.8,dailyCandidateBudget:5};
  const ids=Array.from({length:count},(_,i)=>"https://bounded.example.org/articles/synthetic-"+i);
  const requestEtags=[];
  const rss = '<rss version="2.0"><channel><title>Synthetic bounded journal</title>'+
    ids.map((url,i)=>"<item><title>A distinct fictional research paper chapter "+i+"</title><link>"+
      url+"</link><description>Fictional research details for local validation.</description><pubDate>"+
      new Date(now).toUTCString()+"</pubDate></item>").join("")+"</channel></rss>";
  const fetch1=globalThis.fetch;
  t.mock.method(globalThis,"fetch",async (value,init)=>{
    if(String(value)!==source.feedUrl)return fetch1(value,init);
    const validator=new Headers(init.headers).get("If-None-Match");
    requestEtags.push(validator);
    return new Response(validator?null:rss,{status:validator?304:200,
      headers:{"content-type":"application/rss+xml",etag:'"synthetic-version"'}});
  });
  const first=await refreshDiscoverCatalog(f.env,undefined,[source],{dailyRunDate:day});
  const firstOutbox=await f.read("discover/pg_sync_outbox/"+encodeURIComponent("full:"+day)+".json");
  assert.deepEqual(new Set(first.items.map(i=>i.canonical_url)),new Set(ids));
  assert.deepEqual(new Set(firstOutbox.captured_items.map(i=>i.canonical_url)),new Set(ids));
  const nextDay=new Date(Date.parse(day)+86400000).toISOString().slice(0,10);
  const second=await refreshDiscoverCatalog(f.env,undefined,[source],{dailyRunDate:nextDay});
  assert.deepEqual(requestEtags,[null,'"synthetic-version"']);
  assert.deepEqual(new Set(second.items.map(i=>i.canonical_url)),new Set(ids));
  assert.equal(f.posts.length,0);
});

test("ordinary pagination resumes its durable cursor on the next collection, not page one",async t=>{
  const f=await setup(t,[]);
  f.env.AI=undefined;
  const source={slug:"paged",domain:"paging.example.org",feedUrl:"https://paging.example.org/rss",
    adapter:"rss",name:"Synthetic paged source",topics:["science"],kind:"publisher",isActive:true,
    qualityWeight:0.8,dailyCandidateBudget:1};
  const secondUrl=source.feedUrl+"?page=2";
  const ids=n=>Array.from({length:2},(_,i)=>"https://paging.example.org/articles/synthetic-"+(n+i));
  const xml=(items,next)=>'<rss version="2.0" xmlns:atom="http://www.w3.org/2005/Atom"><channel><title>Synthetic paged source</title>'+
    (next?'<atom:link rel="next" href="'+next+'"/>':"")+items.map((url,i)=>"<item><title>Fictional "+url.split("-").at(-1)+" evidence report "+i+
      "</title><link>"+url+"</link><description>Fictional research details for local validation.</description><pubDate>"+
      new Date(now).toUTCString()+"</pubDate></item>").join("")+"</channel></rss>";
  const requests=[];
  let interrupted=true;
  const fetch1=globalThis.fetch;
  t.mock.method(globalThis,"fetch",async (value,init)=>{
    const url=String(value);
    if(url!==source.feedUrl && url!==secondUrl)return fetch1(value,init);
    const tag=new Headers(init.headers).get("If-None-Match");
    requests.push([url,tag]);
    if(url===secondUrl&&interrupted){interrupted=false;return new Response(null,{status:503});}
    if(url===source.feedUrl&&tag==='"head"') {
      // The original source moved while the old cursor was pending. The old
      // head validator must not be replaced by the page's validator.
      return new Response(xml([...ids(0),...ids(2),...ids(4)],null),{
        headers:{"content-type":"application/rss+xml",etag:'"next-head"'},
      });
    }
    return new Response(tag?null:xml(url===secondUrl?ids(2):ids(0),url===secondUrl?null:secondUrl),{
      status:tag?304:200,headers:{"content-type":"application/rss+xml",etag:url===secondUrl?'"page-two"':'"head"'},
    });
  });
  const on=offset=>new Date(Date.parse(day)+offset*86400000).toISOString().slice(0,10);
  const state=()=>f.read("discover/source-state/v1.json").then(x=>x.paged);
  const urls=result=>new Set(result.items.map(i=>i.canonical_url));
  assert.deepEqual(urls(await refreshDiscoverCatalog(f.env,undefined,[source],{dailyRunDate:on(0)})),new Set(ids(0)));
  assert.equal((await state()).continuation.url,secondUrl);
  assert.equal((await state()).etag,undefined,"never advertise the original head validator before tail commit");
  assert.deepEqual(urls(await refreshDiscoverCatalog(f.env,undefined,[source],{dailyRunDate:on(1)})),new Set(ids(0)));
  assert.equal((await state()).continuation.url,secondUrl);
  const all=new Set([...ids(0),...ids(2)]);
  const put=f.bucket.put.bind(f.bucket);
  let rawWrites=0;
  f.bucket.put=async(key,...rest)=>{
    const result=await put(key,...rest);
    if(key===DISCOVER_CATALOG_R2_KEY&&++rawWrites===1) throw Error("resumed raw capture ACK lost");
    return result;
  };
  await assert.rejects(()=>refreshDiscoverCatalog(f.env,undefined,[source],{dailyRunDate:on(2)}),/resumed raw capture ACK lost/);
  assert.equal((await state()).continuation.url,secondUrl);
  assert.deepEqual(urls(await f.read(DISCOVER_CATALOG_R2_KEY)),all);
  assert.deepEqual(urls(await refreshDiscoverCatalog(f.env,undefined,[source],{dailyRunDate:on(2)})),all);
  assert.equal(rawWrites,1,"a proven successful raw write must not be repeated");
  f.bucket.put=put;
  assert.equal((await state()).continuation,undefined);
  assert.equal((await state()).etag,'"head"');
  const projected=await f.read("discover/pg_sync_outbox/"+encodeURIComponent("full:"+on(2))+".json");
  assert.deepEqual(new Set(projected.captured_items.map(i=>i.canonical_url)),all);
  const changed=new Set([...all,...ids(4)]);
  assert.deepEqual(urls(await refreshDiscoverCatalog(f.env,undefined,[source],{dailyRunDate:on(3)})),changed);
  assert.equal((await state()).etag,'"next-head"');
  assert.deepEqual(urls(await refreshDiscoverCatalog(f.env,undefined,[source],{dailyRunDate:on(4)})),changed);
  assert.deepEqual(requests,[[source.feedUrl,null],[secondUrl,null],[secondUrl,null],[source.feedUrl,'"head"'],[source.feedUrl,'"next-head"']]);
  assert.equal(f.posts.length,0);
});

for(const committed of [false,true]){
  test("ordinary first capture checkpoint ACK interruption, committed="+committed,async t=>{
    const f=await setup(t,[]);
    f.env.AI=undefined;
    const source={slug:"ack",domain:"ack-feed.example.org",feedUrl:"https://ack-feed.example.org/rss",
      adapter:"rss",name:"Synthetic Interrupted",topics:["science"],kind:"publisher",isActive:true,
      qualityWeight:0.8,dailyCandidateBudget:1};
    const originId="https://ack-feed.example.org/articles/fictional";
    const xml='<rss version="2.0"><channel><title>Synthetic Journal</title><item><title>Fictional stable evidence</title>'+
      '<link>'+originId+"</link><pubDate>"+new Date(now).toUTCString()+"</pubDate></item></channel></rss>";
    const fetch1=globalThis.fetch;
    let originCalls=0, tripped=false;
    t.mock.method(globalThis,"fetch",async(value,init)=>{
      if(String(value)!==source.feedUrl)return fetch1(value,init);
      originCalls++;
      assert.equal(new Headers(init.headers).get("If-None-Match"),null);
      return new Response(xml,{headers:{etag:'"input"'}});
    });
    const put=f.bucket.put.bind(f.bucket), checkpoint="discover/acquisition/v1/feed-capture-current.json";
    f.bucket.put=async(key,...rest)=>{
      if(key===checkpoint&&!tripped){
        tripped=true;
        if(committed)await put(key,...rest);
        throw Error("source capture checkpoint ACK lost");
      }
      return put(key,...rest);
    };
    await assert.rejects(()=>refreshDiscoverCatalog(f.env,undefined,[source],{dailyRunDate:day}),/source capture checkpoint ACK lost/);
    assert.equal(Boolean(await f.read(checkpoint)),committed);
    assert.equal((await f.read("discover/source-state/v1.json"))?.ack,undefined);
    const final=await refreshDiscoverCatalog(f.env,undefined,[source],{dailyRunDate:day});
    assert.deepEqual(final.items.map(i=>i.canonical_url),[originId]);
    assert.equal(originCalls,committed?1:2);
    // A retry of an already sealed capture reuses the final receipt entirely.
    const replay=await refreshDiscoverCatalog(f.env,undefined,[source],{dailyRunDate:day});
    assert.deepEqual(replay.items.map(i=>i.canonical_url),[originId]);
    assert.equal(originCalls,committed?1:2);
    assert.deepEqual(Object.keys(await f.read(checkpoint)).sort(),["closed","day","id"]);
    assert.equal(f.posts.length,0);
  });
}

for(const resultSaved of [false,true]){
  test("ordinary model stage ACK loss replays confirmed review without duplicate spend and recovers unsaved crash with bounded retry, saved="+resultSaved,async t=>{
    const f=await setup(t,[]);
    f.env.JEV_MODEL="gemini-2.5-flash";
    const source={slug:"review-ack",domain:"review-ack.example.org",feedUrl:"https://review-ack.example.org/rss",
      adapter:"rss",name:"Synthetic Review",topics:["science"],kind:"publisher",isActive:true,
      qualityWeight:0.8,dailyCandidateBudget:1};
    const url="https://review-ack.example.org/articles/fictional-review";
    const xml='<rss version="2.0"><channel><title>Synthetic Journal</title><item><title>Fictional stable documented archaeological evidence</title>'+
      '<link>'+url+"</link><description>This fictional report documents distinctive synthetic archaeological evidence in a controlled fixture.</description>"+
      "<pubDate>"+new Date(now).toUTCString()+"</pubDate></item></channel></rss>";
    let originCalls=0, tripped=false;
    const fetch1=globalThis.fetch;
    t.mock.method(globalThis,"fetch",async(value,init)=>{
      if(String(value)!==source.feedUrl)return fetch1(value,init);
      originCalls++;
      return new Response(xml,{headers:{etag:'"review-input"'}});
    });
    const put=f.bucket.put.bind(f.bucket);
    const checkpoint="discover/acquisition/v1/feed-capture-current.json";
    f.bucket.put=async(key,body,...rest)=>{
      if(key===checkpoint&&!tripped&&JSON.parse(body).review?.complete){
        tripped=true;
        if(resultSaved)await put(key,body,...rest);
        throw Error("assessment result ACK lost");
      }
      return put(key,body,...rest);
    };
    await assert.rejects(()=>refreshDiscoverCatalog(f.env,undefined,[source],{dailyRunDate:day}),/assessment result ACK lost/);
    assert.equal(f.assessments.length,1);
    assert.equal(Boolean((await f.read(checkpoint)).review.complete),resultSaved);
    const final=await refreshDiscoverCatalog(f.env,undefined,[source],{dailyRunDate:day});
    assert.equal(f.assessments.length,resultSaved?1:2);
    assert.equal(originCalls,1);
    assert.equal(final.items[0].canonical_url,url);
    assert.equal(final.items[0].jev_assessed,true);
    assert.equal(final.feed_review_pending,0);
    assert.equal(final.jev_last_error,null);
    const nextDay=new Date(Date.parse(day)+86400000).toISOString().slice(0,10);
    const later=await refreshDiscoverCatalog(f.env,undefined,[source],{dailyRunDate:nextDay});
    assert.equal(f.assessments.length,resultSaved?1:2,"already-assessed article is reused next day with zero duplicate review");
    assert.equal(later.items[0].canonical_url,url);
    assert.equal(later.feed_review_pending,0);
    assert.equal(f.posts.length,0);
  });
}

test("repeated review persistence crashes halt at the bounded retry ceiling without permanent deadlock next day",async t=>{
  const f=await setup(t,[]);
  const source={slug:"bounded-retry",domain:"bounded-retry.example.org",feedUrl:"https://bounded-retry.example.org/rss",
    adapter:"rss",name:"Synthetic Bounded Retry",topics:["science"],kind:"publisher",isActive:true,
    qualityWeight:0.8,dailyCandidateBudget:1};
  const url="https://bounded-retry.example.org/articles/fictional-retry";
  const xml='<rss version="2.0"><channel><title>Synthetic Journal</title><item><title>Fictional bounded retry resilience article</title>'+
    '<link>'+url+"</link><description>Fictional documented study.</description><pubDate>"+new Date(now).toUTCString()+
    "</pubDate></item></channel></rss>";
  const fetch1=globalThis.fetch;
  t.mock.method(globalThis,"fetch",async(value,init)=>{
    if(String(value)!==source.feedUrl)return fetch1(value,init);
    return new Response(xml,{headers:{etag:'"retry-v1"'}});
  });
  const put=f.bucket.put.bind(f.bucket);
  const checkpoint="discover/acquisition/v1/feed-capture-current.json";
  let blockSave=true;
  f.bucket.put=async(key,body,...rest)=>{
    if(key===checkpoint&&blockSave&&JSON.parse(body).review?.complete){
      throw Error("persistent R2 result write failure");
    }
    return put(key,body,...rest);
  };
  await assert.rejects(()=>refreshDiscoverCatalog(f.env,undefined,[source],{dailyRunDate:day}),/persistent R2 result write failure/);
  await assert.rejects(()=>refreshDiscoverCatalog(f.env,undefined,[source],{dailyRunDate:day}),/persistent R2 result write failure/);
  assert.equal(f.assessments.length,2,"bounded to MAX_REVIEW_RECOVERY_ATTEMPTS=2 per checkpoint");
  const capped=await refreshDiscoverCatalog(f.env,undefined,[source],{dailyRunDate:day});
  assert.equal(f.assessments.length,2,"3rd attempt halts without calling the classifier again");
  assert.equal(capped.jev_last_error,"review_retry_budget_exhausted");
  assert.equal(capped.feed_review_pending,1);
  assert.equal(Boolean(capped.items[0].jev_assessed),false);
  blockSave=false;
  const nextDay=new Date(Date.parse(day)+86400000).toISOString().slice(0,10);
  const healed=await refreshDiscoverCatalog(f.env,undefined,[source],{dailyRunDate:nextDay});
  assert.equal(f.assessments.length,3,"next cycle self-heals cleanly with zero permanent deadlock");
  assert.equal(healed.items[0].jev_assessed,true);
  assert.equal(healed.feed_review_pending,0);
  assert.equal(healed.jev_last_error,null);
});

test("scheduled full capture does not discard verified history by age or admit future/different publishers",async t=>{
  const f=await setup(t,[]);
  f.env.AI=undefined;
  const {PUBLISHER_FEED_AUDIT}=await import("../publisher-feeds.ts");
  const source={slug:"historical-direct",domain:"historical.example.org",feedUrl:"https://historical.example.org/rss",
    adapter:"rss",name:"Synthetic History",topics:["science"],kind:"publisher",isActive:true,
    validationProvenance:PUBLISHER_FEED_AUDIT,qualityWeight:0.8,dailyCandidateBudget:1};
  const old="https://historical.example.org/articles/valid-600-days";
  const entries=[[old,Date.now()-600*86400000],["https://historical.example.org/articles/future-date",Date.now()+86400000],
    ["https://elsewhere.example.org/articles/not-source",Date.now()]];
  const xml='<rss version="2.0"><channel><title>Synthetic History</title>'+entries.map(([url,when],n)=>
    "<item><title>Fictional synthetic history issue "+n+"</title><link>"+url+"</link><pubDate>"+
    new Date(when).toUTCString()+"</pubDate></item>").join("")+"</channel></rss>";
  const fetch1=globalThis.fetch;
  t.mock.method(globalThis,"fetch",async(value,init)=>{
    if(String(value)!==source.feedUrl)return fetch1(value,init);
    return new Response(xml,{headers:{etag:'"archival"'}});
  });
  const result=await refreshDiscoverCatalog(f.env,undefined,[source],{dailyRunDate:day});
  assert.deepEqual(result.items.map(item=>item.canonical_url),[old]);
  assert.equal(result.feed_review_pending,1);
  assert.equal(f.posts.length,0);
});

test("uncommitted source capture and partial review recover across midnight without re-billing confirmed chunks or deadlocking unconfirmed rows",async t=>{
  const f=await setup(t,[]);
  const source={slug:"cross-midnight-ack",domain:"cross-midnight.example.org",feedUrl:"https://cross-midnight.example.org/rss",
    adapter:"rss",name:"Synthetic Overnight Review",topics:["science"],kind:"publisher",isActive:true,
    qualityWeight:0.8,dailyCandidateBudget:1};
  const originals=Array.from({length:170},(_,i)=>"https://cross-midnight.example.org/articles/fictional-original-"+i);
  const fresh="https://cross-midnight.example.org/articles/fictional-new";
  let feedUrls=originals, unsaved=true, requests=0;
  const fetch1=globalThis.fetch;
  t.mock.method(globalThis,"fetch",async(value,init)=>{
    if(String(value)!==source.feedUrl)return fetch1(value,init);
    requests++;
    const xml='<rss version="2.0"><channel><title>Synthetic Journal</title>'+feedUrls.map((url,i)=>
      '<item><title>Fictional stable historical evidence '+url.split("-").at(-1)+" "+i+
      "</title><link>"+url+"</link><description>Fictional observed evidence.</description>"+
      "<pubDate>"+new Date(now).toUTCString()+"</pubDate></item>").join("")+"</channel></rss>";
    return new Response(xml,{headers:{etag:'"day-'+requests+'"'}});
  });
  const assessedCount=()=>f.assessments.reduce((sum,state)=>sum+Object.keys(state.articles).length,0);
  const put=f.bucket.put.bind(f.bucket);
  f.bucket.put=async(key,body,...rest)=>{
    if(key==="discover/acquisition/v1/feed-capture-current.json"&&unsaved&&JSON.parse(body).review?.complete){
      unsaved=false;
      throw Error("assessment result interrupted before raw survived midnight");
    }
    return put(key,body,...rest);
  };
  await assert.rejects(()=>refreshDiscoverCatalog(f.env,undefined,[source],{dailyRunDate:day}),/before raw survived midnight/);
  assert.equal(assessedCount(),170,"chunk 0 (160) saved + chunk 1 (10) interrupted on final save");
  assert.equal((await f.read("discover/acquisition/v1/feed-capture-current.json")).review.rows.length,160);
  assert.equal((await f.read(DISCOVER_CATALOG_R2_KEY)).items.length,0);
  feedUrls=[fresh]; // The source rotated away from all 170 interrupted articles overnight.
  const nextDay=new Date(Date.parse(day)+86400000).toISOString().slice(0,10);
  const recovered=await refreshDiscoverCatalog(f.env,undefined,[source],{dailyRunDate:nextDay});
  assert.equal(requests,2);
  assert.equal(assessedCount(),170+11,"160 confirmed chunk-0 items replayed with 0 spend; only 10 unconfirmed + 1 fresh assessed");
  assert.equal(recovered.items.length,171);
  assert.ok(recovered.items.every(item=>item.jev_assessed===true));
  assert.equal(recovered.feed_review_pending,0);
  const outbox=await f.read("discover/pg_sync_outbox/"+encodeURIComponent("full:"+nextDay)+".json");
  assert.deepEqual(new Set(outbox.captured_items.map(item=>item.canonical_url)),new Set([...originals,fresh]));
});

for(const withdrawn of [false,true]){
  test("an interrupted capture holds an independently paused source without granting current visibility, withdrawn="+withdrawn,async t=>{
    const f=await setup(t,[]);
    f.env.AI=undefined;
    const source=slug=>({slug,domain:slug+".example.org",feedUrl:"https://"+slug+".example.org/rss",
      adapter:"rss",name:"Synthetic "+slug,topics:["science"],kind:"publisher",isActive:true,
      qualityWeight:0.8,dailyCandidateBudget:1});
    const a=source("paused-ack"), b=source("stable-ack");
    const old="https://"+a.domain+"/articles/previous";
    let currentA=old;
    const fetch1=globalThis.fetch;
    t.mock.method(globalThis,"fetch",async(value,init)=>{
      const url=String(value);
      if(url!==a.feedUrl && url!==b.feedUrl)return fetch1(value,init);
      const item=url===a.feedUrl?currentA:"https://"+b.domain+"/articles/healthy";
      return new Response('<rss version="2.0"><channel><title>Synthetic Journal</title><item><title>Distinct fictional source evidence</title>'+
        '<link>'+item+"</link><pubDate>"+new Date(now).toUTCString()+"</pubDate></item></channel></rss>");
    });
    const put=f.bucket.put.bind(f.bucket);
    let unavailable=true;
    f.bucket.put=async(key,...rest)=>{
      if(key===DISCOVER_CATALOG_R2_KEY&&unavailable){unavailable=false;throw Error("raw write not committed");}
      return put(key,...rest);
    };
    await assert.rejects(()=>refreshDiscoverCatalog(f.env,undefined,[a,b],{dailyRunDate:day}),/raw write not committed/);
    const offset=n=>new Date(Date.parse(day)+n*86400000).toISOString().slice(0,10);
    f.directoryRows=[{feed_url:a.feedUrl,domain:a.domain,is_active:false,is_withdrawn:withdrawn}];
    const paused=await refreshDiscoverCatalog(f.env,undefined,[{...a,isActive:false},b],{dailyRunDate:offset(1)});
    assert.ok(!paused.items.some(item=>item.canonical_url===old));
    assert.ok(paused.items.some(item=>item.canonical_url==="https://"+b.domain+"/articles/healthy"));
    assert.equal((await f.read("discover/acquisition/v1/feed-capture-current.json")).parked?.length||0,withdrawn?0:1);
    f.directoryRows=[{feed_url:a.feedUrl,domain:a.domain,is_active:true,is_withdrawn:false}];
    currentA="https://"+a.domain+"/articles/next";
    const current=await refreshDiscoverCatalog(f.env,undefined,[a,b],{dailyRunDate:offset(2)});
    assert.equal(current.items.some(item=>item.canonical_url===old),!withdrawn);
    assert.ok(current.items.some(item=>item.canonical_url===currentA));
    assert.equal(f.posts.length,0);
  });
}

test("ordinary pagination does not advance a validator or request an out-of-scope cursor",async t=>{
  const f=await setup(t,[]);
  f.env.AI=undefined;
  const source={slug:"scoped-cursor",domain:"bounded-cursor.example.org",feedUrl:"https://bounded-cursor.example.org/rss",
    adapter:"rss",name:"Synthetic Cursor",topics:["science"],kind:"publisher",isActive:true,qualityWeight:0.8,dailyCandidateBudget:1};
  const unrelated="https://unrelated-cursor.example.org/path";
  const xml='<rss version="2.0" xmlns:atom="http://www.w3.org/2005/Atom"><channel><title>Synthetic Cursor</title>'+
    '<atom:link rel="next" href="'+unrelated+'"/><item><title>Fictional scope evidence</title><link>'+
    'https://bounded-cursor.example.org/articles/fictional-scope</link><pubDate>'+new Date(now).toUTCString()+
    "</pubDate></item></channel></rss>";
  const fetch1=globalThis.fetch, calls=[];
  t.mock.method(globalThis,"fetch",async(value,init)=>{
    const url=String(value);
    if(url!==source.feedUrl&&url!==unrelated)return fetch1(value,init);
    calls.push(url);
    if(url===unrelated)throw Error("out-of-scope origin contacted");
    return new Response(xml,{headers:{etag:'"unverified-next"'}});
  });
  const result=await refreshDiscoverCatalog(f.env,undefined,[source],{dailyRunDate:day});
  assert.equal(result.items.length,1);
  assert.equal(result.source_failures[source.slug],"feed_continuation_unavailable");
  const state=(await f.read("discover/source-state/v1.json"))[source.slug];
  assert.equal(state.etag,undefined);
  assert.equal(state.continuation,undefined);
  assert.deepEqual(calls,[source.feedUrl]);
});

for (const automatic of ["true", "false"])
test("scheduled publication index (automatic="+automatic+") captures every direct result and resumes without repeat query",async t=>{
  const {PUBLICATION_INDEXES}=await import("../publication-index.ts");
  const f=await setup(t,[]);
  f.env.DISCOVER_AUTOMATIC_READING=automatic;
  f.env.AI=undefined;
  const index={...PUBLICATION_INDEXES[0],dailyCandidateBudget:1};
  const direct=Array.from({length:31},(_,i)=>"https://www."+index.domain+"/world/direct-fictional-"+i);
  const shorts=Array.from({length:8},(_,i)=>"https://reut.rs/short"+i);
  const valid=shorts.slice(0,7).map((_,i)=>"https://www."+index.domain+"/world/resolved-fictional-"+i);
  const cards=[...direct,...shorts].map((uri,i)=>({post:{author:{handle:index.domain},record:{createdAt:now},
    embed:{external:{title:"Fictional long form public research report "+i,uri}}}}));
  const headCalls=[], queries=[], unsafe=[];
  const fetch1=globalThis.fetch;
  t.mock.method(globalThis,"fetch",async(value,init)=>{
    const url=String(value);
    if(url===index.feedUrl){queries.push(url);return Response.json({feed:cards});}
    if(shorts.includes(url)){
      assert.equal(init.method,"HEAD");
      assert.equal(init.redirect,"manual");
      headCalls.push(url);
      const target=valid[shorts.indexOf(url)]||"https://wrong.example.org/foreign";
      return new Response(null,{status:302,headers:{location:target}});
    }
    if(url.includes("wrong.example.org")||url.includes(index.domain+"/world/")){unsafe.push(url);throw Error("unexpected destination fetch");}
    return fetch1(value,init);
  });
  const run=offset=>refreshDiscoverCatalog(f.env,undefined,[index],{
    dailyRunDate:new Date(Date.parse(day)+offset*86400000).toISOString().slice(0,10),
  });
  const keys=result=>new Set(result.items.map(i=>i.canonical_url));
  const state=async()=> (await f.read("discover/source-state/v1.json"))[index.slug].indexContinuation;
  assert.deepEqual(keys(await run(0)),new Set([...direct,...valid.slice(0,3)]));
  assert.equal((await state()).pending.length,5);
  assert.deepEqual(keys(await run(1)),new Set([...direct,...valid.slice(0,6)]));
  assert.equal((await state()).pending.length,2);
  assert.deepEqual(keys(await run(2)),new Set([...direct,...valid]));
  assert.equal((await state()).pending.length,0);
  assert.deepEqual(queries,[index.feedUrl]);
  assert.deepEqual(headCalls,shorts);
  assert.deepEqual(keys(await run(3)),new Set([...direct,...valid]));
  assert.equal(queries.length,2,"only the next ordinary fresh sample queries the provider");
  assert.deepEqual(headCalls,shorts,"a successfully or definitively resolved exact shortlink does not trigger another HEAD");
  assert.deepEqual(unsafe,[]);
  assert.equal(f.posts.length,0);
});

test("previously captured unassessed input uses the review checkpoint when every source fails and recovers without deadlock",async t=>{
  const f=await setup(t,[]);
  const originalAI=f.env.AI;
  f.env.AI=undefined;
  const source={slug:"failed-review",domain:"failed-review.example.org",feedUrl:"https://failed-review.example.org/rss",
    adapter:"rss",name:"Synthetic Review Retry",topics:["science"],kind:"publisher",isActive:true,
    qualityWeight:0.8,dailyCandidateBudget:1};
  const url="https://failed-review.example.org/articles/fictional-owner";
  let available=true,lost=true;
  const fetch1=globalThis.fetch;
  t.mock.method(globalThis,"fetch",async(value,init)=>{
    if(String(value)!==source.feedUrl)return fetch1(value,init);
    if(!available)return new Response(null,{status:503});
    return new Response('<rss version="2.0"><channel><title>Synthetic Journal</title><item><title>Fictional retained review article</title>'+
      '<link>'+url+"</link><description>Fictional research.</description><pubDate>"+new Date(now).toUTCString()+
      "</pubDate></item></channel></rss>");
  });
  const run=offset=>refreshDiscoverCatalog(f.env,undefined,[source],{
    dailyRunDate:new Date(Date.parse(day)+offset*86400000).toISOString().slice(0,10),
  });
  assert.equal((await run(0)).feed_review_pending,1);
  available=false;
  f.env.AI=originalAI;
  const put=f.bucket.put.bind(f.bucket);
  const checkpointKey="discover/acquisition/v1/feed-capture-current.json";
  f.bucket.put=async(key,body,...rest)=>{
    if(key===checkpointKey&&lost&&JSON.parse(body).review?.complete){
      lost=false;
      throw Error("synthetic provider result persistence interruption");
    }
    return put(key,body,...rest);
  };
  await assert.rejects(()=>run(1),/synthetic provider result persistence interruption/);
  assert.equal(f.assessments.length,1);
  const staged=await f.read(checkpointKey);
  assert.equal(staged.review.complete,false,"checkpoint was persisted before calling the classifier even when all sources failed");
  assert.equal(staged.review.attempts,1);
  const after=await run(2);
  assert.equal(f.assessments.length,2,"bounded recovery classifies the retained item cleanly instead of deadlocking forever");
  assert.equal(after.items[0].canonical_url,url);
  assert.equal(after.items[0].jev_assessed,true);
  assert.equal(after.feed_review_pending,0);
  assert.equal(f.posts.length,0);
});

test("a shortlink-only incomplete source leaves no qualifying raw rows or completion proof and resumes later",async t=>{
  const {PUBLICATION_INDEXES}=await import("../publication-index.ts");
  const f=await setup(t,[]);
  await f.bucket.delete([marker,DISCOVER_CATALOG_R2_KEY]);
  f.env.AI=undefined;
  const source={...PUBLICATION_INDEXES[0],dailyCandidateBudget:1};
  const short="https://reut.rs/pending-article";
  const approved="https://www."+source.domain+"/world/fictional-pending";
  let reachable=false,queries=0,head=0;
  const fetch1=globalThis.fetch;
  t.mock.method(globalThis,"fetch",async(value,init)=>{
    const url=String(value);
    if(url===source.feedUrl){
      queries++;
      return Response.json({feed:[{post:{author:{handle:source.domain},record:{createdAt:now},
        embed:{external:{title:"Fictional pending publisher article",uri:short}}}}]});
    }
    if(url===short&&init.method==="HEAD"){
      head++;
      return new Response(null,{status:reachable?302:503,headers:reachable?{location:approved}:{}});
    }
    return fetch1(value,init);
  });
  assert.equal((await refreshDiscoverCatalog(f.env,undefined,[source],{dailyRunDate:day})).items.length,0);
  assert.equal(await f.read(marker),undefined);
  assert.equal(await f.read(DISCOVER_CATALOG_R2_KEY),undefined);
  assert.equal((await f.read("discover/acquisition/v1/feed-capture-current.json")).settled[0].indexContinuation.pending.length,1);
  reachable=true;
  const later=new Date(Date.parse(day)+86400000).toISOString().slice(0,10);
  const recovered=await refreshDiscoverCatalog(f.env,undefined,[source],{dailyRunDate:later});
  assert.deepEqual(recovered.items.map(item=>item.canonical_url),[approved]);
  assert.equal(queries,1);
  assert.equal(head,2,"a real failed shortlink is retried without a second discovery query");
  assert.equal(f.posts.length,0);
});

test("completed source receipt separates actual settled fresh, empty, 304, parse failure, transport and not attempted",async t=>{
  const f=await setup(t,[]);
  const tests=["fresh","empty","unchanged","invalid","transport","paused"];
  const input=tests.map(slug=>({slug,domain:slug+".example.org",feedUrl:"https://"+slug+".example.org/rss",
    adapter:"rss",name:"Synthetic "+slug,topics:["science"],kind:"publisher",isActive:slug!=="paused",
    qualityWeight:0.8,dailyCandidateBudget:10}));
  const previous=new Date(Date.parse(day)-86400000).toISOString().slice(0,10);
  f.snapshot.daily_run_date=previous;
  await f.save();
  let priorWarmup=true;
  const capturedUrl="https://fresh.example.org/articles/synthetic-new";
  const seen=[];
  t.mock.method(globalThis,"fetch",async (value,init)=>{
    const u=new URL(String(value));
    seen.push(u.host);
    const rss = entries => new Response('<rss version="2.0"><channel><title>Synthetic Journal</title>'+
      entries+"</channel></rss>",{headers:{"content-type":"application/rss+xml"}});
    if(u.host==="fresh.example.org"){
      const entry="<item><title>Independent Synthetic Astronomy Witness</title><link>"+capturedUrl+"</link>"+
        "<description>A distinctive article synopsis safely tagged in this fixture.</description><pubDate>"+
        new Date(now).toUTCString()+"</pubDate></item>";
      return rss(entry+entry);
    }
    if(u.host==="empty.example.org")return rss("");
    if(u.host==="unchanged.example.org"){
      if(priorWarmup){
        const prior=rss("<item><title>Earlier Synthetic Research Notes</title><link>https://unchanged.example.org/articles/prior</link><pubDate>"+
          new Date(now).toUTCString()+"</pubDate></item>");
        prior.headers.set("etag","old");
        return prior;
      }
      assert.equal(new Headers(init.headers).get("If-None-Match"),"old");return new Response(null,{status:304});
    }
    if(u.host==="invalid.example.org")return new Response("<rss><channel><malformed>");
    if(u.host==="transport.example.org")throw new TypeError("synthetic network error");
    throw new Error("Unexpected network");
  });
  await refreshDiscoverCatalog(f.env,undefined,[input[2]],{dailyRunDate:previous});
  priorWarmup=false;
  seen.length=0;
  const result=await refreshDiscoverCatalog(f.env,undefined,input,{dailyRunDate:day});
  assert.equal(result.items.length,2);
  const receipt=await f.read(marker);
  const condensed=Object.fromEntries(receipt.sourceSettlement.map(row=>[row.publisher,
    [row.disposition,row.observedDistinct,row.durableCapturedDistinct]]));
  assert.deepEqual(condensed,{
    "fresh.example.org":["parsed",1,1],
    "empty.example.org":["verified_empty_feed",0,0],
    "unchanged.example.org":["conditional_unchanged",null,0],
    "invalid.example.org":["invalid_feed",null,0],
    "transport.example.org":["unavailable",null,0],
    "paused.example.org":["not_attempted",null,0],
  });
  assert.equal(receipt.sourceSettlement.find(row=>row.publisher==="paused.example.org").notAttempted,"paused");
  assert.equal(receipt.sourceSettlement.find(row=>row.publisher==="empty.example.org").rawEntries,0);
  assert.equal(receipt.sourceSettlement.find(row=>row.publisher==="fresh.example.org").rawEntries,2);
  assert.deepEqual(receipt.publisherCapture.find(row=>row.publisher==="fresh.example.org"),{
    publisher:"fresh.example.org",sources:1,durableCapturedDistinct:1,incompleteSourceObservations:1,
    status:"captured",dispositions:{parsed:1}
  });
  const status=publisher=>receipt.publisherCapture.find(v=>v.publisher===publisher+".example.org").status;
  assert.equal(status("empty"),"zero_captured");
  for(const publisher of ["unchanged","invalid","transport","paused"])assert.equal(status(publisher),"observation_incomplete");
  assert.equal(receipt.run_date,day);
  assert.equal(receipt.captureIntake.runDate,day);
  assert.equal(receipt.captureIntake.syncKey,"full:"+day);
  const outbox=await f.read("discover/pg_sync_outbox/"+encodeURIComponent(receipt.captureIntake.syncKey)+".json");
  assert.equal(outbox.items_fingerprint,receipt.captureIntake.outboxFingerprint);
  const before=[...seen];
  await scheduleDailyReading(f.env,clock("05:15"));
  assert.deepEqual(seen,before,"the existing day marker prevents another origin poll");
  assert.deepEqual(await f.read(marker),receipt,"duplicate scheduled delivery does not record another receipt");
  assert.equal(seen.includes("paused.example.org"),false);
  assert.equal(JSON.stringify(receipt.sourceSettlement).includes(capturedUrl),false);
  assert.ok([...f.bucket.store.keys()].some(key=>key.includes("outbox")));
});


test("publisher capture denominators do not double count shared canonical metadata or report an uncommitted outbox",async()=>{
  const {publisherCaptureReceipt, sourceSettlementReceipt}=await import("../discover-source-settlement.ts");
  const url="https://same-publisher.example.org/articles/fixture";
  const common={publisher:"same-publisher.example.org",disposition:"parsed",observed:[url],rawEntries:1};
  const rows=[{...common,source:"official-rss",feedRef:"exact-rss"},{...common,source:"official-index",feedRef:"exact-index"}];
  const captured=sourceSettlementReceipt(rows,[{source:"official-index",url},{source:"official-index",url}]);
  assert.deepEqual(captured.map(row=>row.durableCapturedDistinct),[0,1]);
  assert.equal(publisherCaptureReceipt(captured)[0].durableCapturedDistinct,1);
  const absent=publisherCaptureReceipt(sourceSettlementReceipt(rows,null))[0];
  assert.equal(absent.durableCapturedDistinct,null);
  assert.equal(absent.status,"intake_unconfirmed");
});

for(const mode of ["no-matches","mixed","all-failed","match","valid-null-siblings"]){
  test("bounded index observation stays distinct from both complete zero and fresh transport failure: "+mode,async t=>{
    const {PUBLICATION_INDEXES}=await import("../publication-index.ts");
    const f=await setup(t,[]);
    const index=PUBLICATION_INDEXES[0];
    const ordinary={slug:"fixture-feed",domain:"fixture-feed.example.org",feedUrl:"https://fixture-feed.example.org/rss",
      adapter:"rss",name:"Synthetic Source",topics:["science"],kind:"publisher",isActive:true,
      qualityWeight:0.8,dailyCandidateBudget:10};
    const calls=[];
    const rss=(entries="")=>new Response('<rss version="2.0"><channel><title>Synthetic Journal</title>'+entries+"</channel></rss>");
    t.mock.method(globalThis,"fetch",async value=>{
      const url=new URL(String(value));
      calls.push(url.host);
      if(url.host==="fixture-feed.example.org")return rss(
        "<item><title>Independent Synthetic Astronomy Witness</title><link>https://fixture-feed.example.org/articles/example</link>"+
        "<description>Distinctive fictional article synopsis.</description><pubDate>"+new Date(now).toUTCString()+"</pubDate></item>");
      if(url.host==="public.api.bsky.app"){
        if(mode==="mixed")return Response.json({feed:[null]});
        if(mode==="all-failed")return new Response(null,{status:503});
        const good={post:{author:{handle:index.domain},record:{createdAt:now},
          embed:{external:{title:"Independent Synthetic Index Witness",uri:"https://"+index.domain+"/world/synthetic-article-example"}}}};
        return Response.json({feed:mode==="match"?[good]:mode==="valid-null-siblings"?[null,good,{wrong_shape:true}]:[]});
      }
      if(url.host==="www.bing.com"){
        if(mode==="mixed")return new Response(null,{status:503});
        return mode==="all-failed"?new Response("<html>not a feed</html>"):rss();
      }
      if(url.host==="hn.algolia.com"){
        return mode==="all-failed"?new Response(null,{status:503}):Response.json({hits:[]});
      }
      throw new Error("Unexpected network");
    });
    await refreshDiscoverCatalog(f.env,undefined,[ordinary,index],{dailyRunDate:day});
    const receipt=await f.read(marker);
    const source=receipt.sourceSettlement.find(x=>x.publisher===index.domain);
    const aggregate=receipt.publisherCapture.find(x=>x.publisher===index.domain);
    const expected={
      "no-matches":["sampled",0,{parsed:3,partial:0,malformed:0,unavailable:0}],
      "mixed":["sampled",0,{parsed:1,partial:0,malformed:1,unavailable:1}],
      "all-failed":["unavailable",null,{parsed:0,partial:0,malformed:1,unavailable:2}],
      "match":["sampled",1,{parsed:1,partial:0,malformed:0,unavailable:0}],
      "valid-null-siblings":["sampled",1,{parsed:0,partial:1,malformed:0,unavailable:0}],
    }[mode];
    assert.deepEqual([source.disposition,source.observedDistinct,source.indexEvidence],expected);
    assert.equal(aggregate.incompleteSourceObservations,1);
    const matched=mode==="match"||mode==="valid-null-siblings";
    assert.equal(aggregate.status,matched?"captured":"observation_incomplete");
    assert.deepEqual(calls.filter(host=>["public.api.bsky.app","www.bing.com","hn.algolia.com"].includes(host)),
      matched?["public.api.bsky.app"]:["public.api.bsky.app","www.bing.com","hn.algolia.com"]);
    assert.equal(calls.includes(index.domain),false,"index discovery must not request the publisher");
    const outbox=await f.read("discover/pg_sync_outbox/"+encodeURIComponent(receipt.captureIntake.syncKey)+".json");
    const contract=outbox.run.source_capture.publishers.find(x=>x.publisher===index.domain).receipts[0];
    assert.deepEqual(contract.index_evidence,expected[2]);
    assert.equal(contract.observed_distinct,expected[1]);
  });
}
test("approved stored body skips the entire acquisition queue",async t=>{
  const from=await priorPool(t,1);
  const f=await nextPool(t,from,0);
  const row=from.f.items[0];
  const key=readingKey(row.canonical_url);
  f.bucket.store.get(key).uploaded=new Date(Date.now()-3*3600_000);
  const oldProof=await f.bucket.get(key);
  f.items.push(row);
  f.snapshot.item_count=f.items.length;
  await f.save();
  assert.deepEqual(await startFree(f),[]);
  assert.deepEqual(f.tasks,[],"a retained body adds no new publication wake");
  await f.execute(cycle);
  const pool=await f.read(PUBLISHED_READING_KEY);
  assert.equal(pool.items.some(i=>i.id===row.id&&i.jev_evidence_hash===row.jev_evidence_hash),true);
  assert.equal(f.posts.length,0);
  assert.equal(f.calls.length,0,"unchanged still-current approval already owns a valid body");
  const receipt=await f.read(base+"complete.json");
  assert.deepEqual(receipt.free,{});
  assert.equal(receipt.published.articles,0);
  assert.equal(receipt.published.retained_articles,1);
  assert.equal((await f.bucket.get(key)).etag,oldProof.etag);
  assert.equal((await f.bucket.get(key)).uploaded.getTime(),oldProof.uploaded.getTime());
});

for(const kind of ["expired","changed-approved-tuple","withdrawn-after-selection"]) {
  test("stored approval bypasses repeated acquisition: "+kind,async t=>{
    const from=await priorPool(t,1);
    const f=await nextPool(t,from,0);
    const old=from.f.items[0];
    const key=readingKey(old.canonical_url);
    f.bucket.store.get(key).uploaded=new Date(Date.now()-(kind==="expired"?READING_TTL+3600_000:3*3600_000));
    const item={...old};
    if(kind==="changed-approved-tuple") {
      item.title="A different assessment needs a current body";
      await assessCatalogBatch(f.env,[item]);
      assert.notEqual(item.jev_evidence_hash,old.jev_evidence_hash);
    }
    f.items.push(item);
    f.snapshot.item_count=f.items.length;
    await f.save();
    const jobs=await startFree(f);
    assert.deepEqual(jobs,[]);
    if (kind==="withdrawn-after-selection") await withdraw(f,[old]);
    await f.execute(cycle);
    assert.equal(f.posts.length+f.calls.length,0);
    const result=await f.read(PUBLISHED_READING_KEY);
    if (kind==="withdrawn-after-selection") {
      assert.deepEqual(result.items,[]);
      assert.deepEqual(result.withdrawn_article_digests,[readingDigest(old.canonical_url)]);
    } else {
      assert.deepEqual(result.items,from.prior.items);
      assert.equal((await f.bucket.get(key)).etag,from.f.bucket.store.get(key).etag);
    }
  });
}

test("one publication invocation shares its verified raw catalog and ordinary source directory",async t=>{
  const from=await priorPool(t,3);
  const f=await nextPool(t,from,1);
  const [stage]=await startFree(f);
  await f.execute(stage.body);
  let rawReads=0,directoryReads=0;
  const r2=f.bucket.get.bind(f.bucket);
  f.bucket.get=async(k,...rest)=>{
    if(k===DISCOVER_CATALOG_R2_KEY)rawReads++;
    return r2(k,...rest);
  };
  const fetch1=globalThis.fetch;
  t.mock.method(globalThis,"fetch",async (input,init)=>{
    const url=String(input);
    if(url.endsWith("/source-directory")||url.endsWith("/source-states"))directoryReads++;
    return fetch1(input,init);
  });
  await f.execute(projection);
  assert.equal((await f.read(PUBLISHED_READING_KEY)).items.length,4);
  assert.equal(rawReads,1);
  assert.equal(directoryReads,1);
});

test("a competing publication during the single raw read still wins the pointer CAS",async t=>{
  const from=await priorPool(t,1);
  const f=await nextPool(t,from,1);
  const [stage]=await startFree(f);
  await f.execute(stage.body);
  const r2=f.bucket.get.bind(f.bucket);
  const winning={...await f.read(PUBLISHED_READING_KEY),competing_publication:true};
  let replaced=false;
  f.bucket.get=async(k,...rest)=>{
    const value=await r2(k,...rest);
    if(k===DISCOVER_CATALOG_R2_KEY&&!replaced){
      replaced=true;
      await f.bucket.put(PUBLISHED_READING_KEY,JSON.stringify(winning));
    }
    return value;
  };
  await assert.rejects(()=>f.execute(projection),/publication_changed/);
  assert.equal(replaced,true);
  assert.deepEqual(await f.read(PUBLISHED_READING_KEY),winning);
});

test("the one publication snapshot cannot outlive its lease during a slow directory read",async t=>{
  const from=await priorPool(t,1);
  const f=await nextPool(t,from,1);
  const [stage]=await startFree(f);
  await f.execute(stage.body);
  const started=Date.now();
  let mockNow=started;
  t.mock.method(Date,"now",()=>mockNow);
  // Valid when read, stale by the time the current source directory returns.
  f.snapshot.run_completed_at=new Date(started-READING_TTL+1).toISOString();
  await f.save();
  const existing=await f.bucket.get(PUBLISHED_READING_KEY);
  const fetch1=globalThis.fetch;
  let directoryReads=0;
  t.mock.method(globalThis,"fetch",async (input,init)=>{
    const url=String(input);
    if(url.endsWith("/source-directory")||url.endsWith("/source-states")){
      directoryReads++;
      mockNow+=5;
    }
    return fetch1(input,init);
  });
  await assert.rejects(()=>f.execute(projection),/reading_catalog_not_current/);
  assert.equal(directoryReads,1);
  assert.equal(await f.bucket.get(PUBLISHED_READING_KEY),existing);
});

for(const loseAck of [false,true]) test("verified empty ordinary collection replays its exact receipt without a raw pointer: "+loseAck,async t=>{
  const f=await setup(t,[]);
  f.env.AI=undefined;
  const origin="empty-source.example.org";
  const source={slug:"exact-empty-feed",domain:origin,feedUrl:"https://"+origin+"/rss",
    adapter:"rss",name:"Synthetic empty journal",topics:["science"],kind:"publisher",isActive:true,
    qualityWeight:0.8,dailyCandidateBudget:5};
  let upstream=0, finalCalls=0;
  t.mock.method(globalThis,"fetch",async (value,init)=>{
    if(new URL(String(value)).host==="backend.example"){
      const request=JSON.parse(init.body);
      assert.equal(init.headers["X-Worker-Secret"],"example");
      assert.equal(request.sync_key,"full:"+day+":run");
      assert.deepEqual(request.items,[]);
      finalCalls++;
      const hash=request.run.source_capture.outbox_fingerprint+":"+request.run.source_capture_digest;
      return Response.json(catalogReceipt(request),{headers:{"X-ReaderPod-Source-Capture-Final":hash,"Cache-Control":"private, no-store"}});
    }
    assert.equal(new URL(String(value)).host,origin);
    upstream++;
    return new Response('<rss version="2.0"><channel><title>A verified empty journal</title></channel></rss>',{
      headers:{etag:'"empty"'}
    });
  });
  const rawBefore=await f.read(DISCOVER_CATALOG_R2_KEY);
  const put=f.bucket.put.bind(f.bucket);
  if(loseAck) f.bucket.put=async(key,...args)=>{
    const result=await put(key,...args);
    if(key===marker)throw Error("synthetic marker ACK lost");
    return result;
  };
  const run=()=>refreshDiscoverCatalog(f.env,undefined,[source],{dailyRunDate:day});
  if(loseAck) await assert.rejects(run,/synthetic marker ACK lost/);
  else assert.equal((await run()).collection_verified_empty,true);
  f.bucket.put=put;
  const authoritative=await f.read(marker);
  const fingerprint=authoritative.captureIntake.outboxFingerprint;
  const outboxKey="discover/pg_sync_outbox/"+encodeURIComponent("full:"+day)+".json";
  assert.equal((await f.read(outboxKey)).items_fingerprint,fingerprint);
  assert.equal((await f.read(outboxKey)).run.source_capture.completion,"verified_empty");
  assert.equal((await run()).collection_verified_empty,true);
  assert.equal(upstream,1);
  assert.deepEqual(await f.read(marker),authoritative);
  assert.deepEqual(await f.read(DISCOVER_CATALOG_R2_KEY),rawBefore);
  for (const wrong of [
    {...authoritative,capture_checkpoint_id:"different-checkpoint"},
    {...authoritative,captureIntake:{...authoritative.captureIntake,syncKey:"full:wrong-day"}},
    {...authoritative,captureIntake:{...authoritative.captureIntake,settlementDigest:"f".repeat(64)}},
    {...authoritative,captureIntake:{...authoritative.captureIntake,outboxFingerprint:"e".repeat(64)}},
  ]) {
    await f.bucket.put(marker, JSON.stringify(wrong), {customMetadata:{source_capture:"verified_empty"}});
    await assert.rejects(run,/discover_capture_checkpoint_changed/);
    assert.equal(upstream,1);
    assert.deepEqual(await f.read(marker),wrong);
    assert.equal((await f.read(outboxKey)).items_fingerprint,fingerprint);
  }
  await f.bucket.put(marker,JSON.stringify(authoritative),{customMetadata:{source_capture:"verified_empty"}});
  const pending=(await f.read(outboxKey));
  let acked=0;
  await worker.queue({messages:[{body:pending,attempts:1,ack(){acked++;},
    retry(){assert.fail("unexpected verified empty intake retry");}}]},f.env,context);
  assert.equal(acked,1);
  assert.equal(finalCalls,1);
  assert.equal(await f.read(outboxKey),undefined);
  assert.equal((await run()).collection_verified_empty,true,"settled success is enough after outbox cleanup");
  assert.equal(upstream,1);
});

test("an empty first feed page with a valid next cursor survives another source committing", async t=>{
  const f=await setup(t,[]);
  f.env.AI=undefined;
  const sources=["paged-empty","sibling"].map(slug=>({
    slug,domain:slug+".example.org",feedUrl:"https://"+slug+".example.org/rss",
    adapter:"rss",name:"Synthetic "+slug,topics:["science"],kind:"publisher",isActive:true,
    qualityWeight:0.8,dailyCandidateBudget:5,
  }));
  const [paged,sibling]=sources;
  const next=paged.feedUrl+"?page=2";
  const tail="https://"+paged.domain+"/articles/synthetic-tail";
  const kept="https://"+sibling.domain+"/articles/synthetic-ordinary";
  const requests=[];
  const rss=(url,cursor)=>'<rss version="2.0" xmlns:atom="http://www.w3.org/2005/Atom"><channel><title>Synthetic journal</title>'+
    (cursor?'<atom:link rel="next" href="'+cursor+'"/>':"")+
    (url?"<item><title>Fictional Research Witness</title><link>"+url+
      "</link><pubDate>"+new Date(now).toUTCString()+"</pubDate></item>":"")+"</channel></rss>";
  let tailFailure=true;
  t.mock.method(globalThis,"fetch",async (value,init)=>{
    const url=String(value);
    const tag=new Headers(init.headers).get("If-None-Match");
    requests.push([url,tag]);
    if(url===paged.feedUrl)return new Response(rss(null,next),{headers:{etag:'"head"'}});
    if(url===next&&tailFailure){tailFailure=false;return new Response(null,{status:503});}
    if(url===next)return new Response(rss(tail));
    if(url===sibling.feedUrl)return new Response(tag?null:rss(kept),{status:tag?304:200,headers:{etag:'"sibling"'}});
    throw Error("unexpected synthetic URL");
  });
  const run=offset=>refreshDiscoverCatalog(f.env,undefined,sources,{
    dailyRunDate:new Date(Date.parse(day)+offset*86400000).toISOString().slice(0,10),
  });
  const state=async()=>(await f.read("discover/source-state/v1.json"))[paged.slug];
  assert.deepEqual((await run(0)).items.map(row=>row.canonical_url),[kept]);
  assert.equal((await state()).etag,undefined);
  assert.equal((await state()).continuation?.url,next);
  assert.equal((await f.read(marker)).sourceSettlement.find(row=>row.publisher===paged.domain).disposition,"sampled");
  assert.deepEqual((await run(1)).items.map(row=>row.canonical_url),[kept]);
  assert.equal((await state()).continuation?.url,next);
  assert.deepEqual(new Set((await run(2)).items.map(row=>row.canonical_url)),new Set([kept,tail]));
  assert.equal((await state()).etag,'"head"');
  assert.equal((await state()).continuation,undefined);
  assert.deepEqual(requests.filter(([url])=>url.startsWith(paged.feedUrl)),[[paged.feedUrl,null],[next,null],[next,null]]);
});

for(const mode of ["paginated","clipped","index"]){
  test("incomplete source coverage retains previously assessed exact source rows: "+mode,async t=>{
    const f=await setup(t,[]);
    f.env.AI=undefined;
    const source=mode==="index"?{...(await import("../publication-index.ts")).PUBLICATION_INDEXES[0],dailyCandidateBudget:1}
      : {slug:"existing",domain:"existing-source.example.org",feedUrl:"https://existing-source.example.org/rss",
          adapter:"rss",name:"Synthetic Existing Publisher",topics:["science"],kind:"publisher",isActive:true,
          qualityWeight:0.8,dailyCandidateBudget:5};
    const url=suffix=>"https://"+source.domain+"/world/fictional-"+suffix;
    const entry=suffix=>"<item><title>Synthetic Detailed Report "+suffix+"</title><link>"+url(suffix)+
      "</link><pubDate>"+new Date(now).toUTCString()+"</pubDate></item>";
    const card=(target,i)=>({post:{author:{handle:source.domain},record:{createdAt:now},
      embed:{external:{title:"Synthetic Detailed Report "+i,uri:target}}}});
    const rss=(entry,next="")=>'<rss version="2.0" xmlns:atom="http://www.w3.org/2005/Atom"><channel><title>Witness Journal</title>'+
      next+entry+"</channel></rss>";
    let first=true;
    t.mock.method(globalThis,"fetch",async (value,init)=>{
      const target=String(value);
      if(target.startsWith("https://reut.rs/")){
        assert.equal(init.method,"HEAD");
        return new Response(null,{status:302,headers:{location:url("resolved-"+target.at(-1))}});
      }
      assert.equal(target,source.feedUrl);
      if(mode==="index")return Response.json({feed:first?[card(url("retained"),"old")]:
        [card(url("current"),"new"),...Array.from({length:7},(_,i)=>card("https://reut.rs/hold"+i,i))]});
      if(first)return new Response(rss(entry("retained")));
      if(mode==="paginated")return new Response(rss(entry("current"),'<atom:link rel="next" href="'+source.feedUrl+'?page=2"/>'));
      return new Response('<rss><channel><title>Clipped Witness</title>'+entry("current")+
        '<item><title>Unfinished'+("z".repeat(4*1024*1024))+'</title></item></channel></rss>');
    });
    const opts=offset=>({dailyRunDate:new Date(Date.parse(day)+offset*86400000).toISOString().slice(0,10)});
    const prior=await refreshDiscoverCatalog(f.env,undefined,[source],opts(0));
    assert.equal(prior.items.length,1);
    prior.items[0].jev_assessed=true;
    await f.bucket.put(DISCOVER_CATALOG_R2_KEY,JSON.stringify(prior));
    first=false;
    const current=await refreshDiscoverCatalog(f.env,undefined,[source],opts(1));
    assert.ok(current.items.some(item=>item.canonical_url===url("current")));
    assert.ok(current.items.some(item=>item.canonical_url===url("retained")&&item.jev_assessed));
  });
}

const nonPublisherFeedKinds=["author","newsletter","podcast","curator"];
for(const platform of ["native","configured","previously-learned","new-generator","json-feed","publisher-aggregator",...nonPublisherFeedKinds]){
  test("head-only channel never stages or requests an advertised archive page: "+platform,async t=>{
    const f=await setup(t,[]);
    f.env.AI=undefined;
    const domain=platform==="native"?"synthetic-discover-only.substack.com":"synthetic-feed-only.example.org";
    const source={slug:"feed-only-paging",domain,feedUrl:"https://"+domain+"/feed",
      adapter:"rss",name:"Synthetic RSS-only publication",topics:["science"],
      kind:nonPublisherFeedKinds.includes(platform)?platform:"publisher",isActive:true,
      isLinkAggregator:platform==="publisher-aggregator",qualityWeight:0.8,dailyCandidateBudget:5,
      ...(platform==="configured"?{sourceCategory:"substack"}:{})};
    if(platform==="previously-learned")await f.bucket.put("discover/rss-only/v1.json",JSON.stringify([domain]));
    const root=source.feedUrl, next=root+"?page=2", calls=[];
    const internalFetch=globalThis.fetch;
    t.mock.method(globalThis,"fetch",async (value,init)=>{
      if(new URL(String(value)).hostname==="backend.example")return internalFetch(value,init);
      calls.push(String(value));
      assert.equal(String(value),root);
      if(platform==="json-feed")return Response.json({version:"https://jsonfeed.org/version/1.1",
        title:"Synthetic JSON publisher",next_url:next,items:[{id:"one",url:"https://"+domain+"/article/first",
          title:"One Fictional JSON Feed Article",date_published:now,content_text:"Fictional fixture."}]});
      const body='<rss version="2.0" xmlns:atom="http://www.w3.org/2005/Atom"><channel><title>Synthetic Feed-only</title>'+
        (platform==="new-generator"?"<generator>Substack</generator>":"")+
        '<atom:link rel="next" href="'+next+'"/><item><title>One Fictional RSS Newsletter</title>'+
        '<link>https://'+domain+'/p/first</link><author>Fictional Author</author><pubDate>'+
        new Date(now).toUTCString()+"</pubDate></item></channel></rss>";
      return new Response(body,{headers:{etag:'"head"'}});
    });
    const collect=offset=>refreshDiscoverCatalog(f.env,undefined,[source],{
      dailyRunDate:new Date(Date.parse(day)+offset*86400000).toISOString().slice(0,10),
    });
    const initial=await collect(0);
    assert.equal(initial.items.length,1,"allow fresh head metadata");
    const state=await f.read("discover/source-state/v1.json");
    assert.equal(state[source.slug].continuation,undefined);
    assert.equal(state[source.slug].etag,undefined,"the RSS-only prefix is not a complete feed");
    if(platform==="new-generator"){
      // A pending page staged before RSS-only discovery cannot slip through
      // the next run even with a real prior coverage digest.
      state[source.slug].captureCoverage=readingDigest(JSON.stringify(initial.items.map(row=>row.canonical_url).sort()));
      state[source.slug].continuation={url:next,origin:new URL(root).origin,seen:[readingDigest(root)],etag:'"head"'};
      await f.bucket.put("discover/source-state/v1.json",JSON.stringify(state));
    }
    await collect(1);
    assert.deepEqual(calls,[root,root],"the next scheduled poll remains on the feed head");
  });
}

test("an ordinary head redirect does not delegate cursor scope to a different origin",async t=>{
  const f=await setup(t,[]);
  f.env.AI=undefined;
  const domain="enrolled-head.example.org";
  const source={slug:"enrolled-origin",domain,feedUrl:"https://"+domain+"/rss",adapter:"rss",
    name:"Synthetic Enrolled Head",topics:["science"],kind:"publisher",isActive:true,qualityWeight:0.8,dailyCandidateBudget:5};
  const landing="https://alternate-head.example.org/rss", page=landing+"?page=2", requests=[];
  const internalFetch=globalThis.fetch;
  t.mock.method(globalThis,"fetch",async (input,init)=>{
    const url=String(input);
    if(new URL(url).hostname==="backend.example")return internalFetch(input,init);
    requests.push(url);
    if(url===source.feedUrl)return new Response(null,{status:302,headers:{location:landing}});
    assert.equal(url,landing);
    return new Response('<rss version="2.0" xmlns:atom="http://www.w3.org/2005/Atom"><channel><title>Synthetic Journal</title>'+
      '<atom:link rel="next" href="'+page+'"/><item><title>One Current Fictional Paper</title>'+
      '<link>https://'+domain+'/articles/fictional</link><pubDate>'+new Date(now).toUTCString()+
      "</pubDate></item></channel></rss>");
  });
  const snapshot=await refreshDiscoverCatalog(f.env,undefined,[source],{dailyRunDate:day});
  assert.equal(snapshot.items.length,1);
  const state=(await f.read("discover/source-state/v1.json"))[source.slug];
  assert.equal(state.continuation,undefined);
  assert.equal(state.etag,undefined);
  assert.deepEqual(requests,[source.feedUrl,landing]);
});


test("#299 actual Daily starts from all qualified rows, serializes admission, and uses its slate in signed Discover", async t => {
  const f=await setup(t,[]);
  const sites = [
    ["reuters.com", 12, "traditional_media"],
    ["regular-publisher.example.org", 13, "traditional_media"],
    ["independent-writer.example.org", 8, "independent_blog"],
    // A genuine third ordinary story needs a final list of at least 60.
    ...Array.from({length:55},(_,i)=>["magazine-"+i+".example.org",1,"traditional_media"]),
  ];
  const byHost = new Map();
  f.directoryRows = sites.map(([domain, size, source_category], i) => {
    const slug = "source-"+i;
    const feed_url = "https://"+domain+"/specific-feed";
    byHost.set(domain, source_category);
    for(let n=0;n<size;n++) f.items.push(article(slug+"-"+n,{
      canonical_url:"https://"+domain+"/articles/"+slug+"-"+n,
      source_name:slug,source_slug:slug,source_domain:domain,
      daily_feed_key:readingDigest(JSON.stringify([feed_url,domain,"rss"])),
    }));
    return {domain, slug, name:slug, feed_url, is_active:true, is_withdrawn:false, source_category};
  });
  // A qualified six-year-old original participates beside today's articles;
  // this is not a "today's published_at" list or a replacement of old works.
  const historic=article("old-unread",{published_at:"2020-03-04T00:00:00Z"});
  f.history.archive.push(historic);
  f.syntheticOrigins=new Set(byHost.keys());
  const prose="Research reports establish a repeatable result under the public reading rules. ".repeat(24);
  for(const row of [...f.items,historic]) await f.bucket.put(readingKey(row.canonical_url),JSON.stringify({
    canonical_url:row.canonical_url,access_state:"public_full",markdown_body:prose,
    quality_signals:{word_count:250},
    blocks:Array.from({length:3},()=>({plain_text:prose})),
  }),{customMetadata:{words:"250"}});
  await assessCatalogBatch(f.env,f.items);
  await f.save();
  const acquire=await startFree(f);
  assert.equal(acquire.length,f.items.length+1);
  for(const x of acquire) await f.execute(x.body);
  // Explicit simultaneous wake-up: both try the same authoritative parent.
  let pinned=0, releaseReaders;
  const barrier=new Promise(resolve=>{releaseReaders=resolve;});
  const read=f.bucket.get;
  f.bucket.get=async key=>{
    const object=await read(key);
    if(key===PUBLISHED_READING_KEY && pinned<2) {
      if(++pinned===2) releaseReaders();
      await barrier;
    }
    return object;
  };
  const projection={kind:"discover_publish",day};
  const race=await Promise.allSettled([f.execute(projection),f.execute(projection)]);
  f.bucket.get=read;
  assert.equal(pinned,2);
  assert.equal(race.filter(x=>x.status==="fulfilled").length,1);
  assert.match(String(race.find(x=>x.status==="rejected").reason),/publication_changed/);
  await f.execute(cycle);
  await f.drain();
  const release=await f.read(PUBLISHED_READING_KEY);
  const report=await f.read(base+"complete.json");
  assert.equal(release.items.length,f.items.length+1);
  assert.equal(release.recommendations.day,day);
  assert.deepEqual(report.published.recommendation_keys,release.recommendations.keys);
  assert.ok(release.recommendations.keys.includes(historic.canonical_url));
  const concentration = keys => {
    const counts = new Map();
    for(const key of keys) {
      const host=new URL(key).hostname;
      counts.set(host,(counts.get(host)??0)+1);
    }
    for(const [host,n] of counts) assert.ok(n*100<=keys.length*(host==="reuters.com"?10:5),host);
    assert.ok((counts.get("independent-writer.example.org")??0)<=2);
    assert.equal(new Set(keys).size,keys.length);
    return counts;
  };
  const dailyCounts=concentration(release.recommendations.keys);
  assert.equal(dailyCounts.get("regular-publisher.example.org"),3);
  assert.equal(dailyCounts.get("reuters.com"),6);
  assert.equal(dailyCounts.get("independent-writer.example.org"),2);

  const readPolicy={"X-ReaderPod-Discover-Policy":"completed-v3"};
  const membership=new Set(release.recommendations.keys);
  const oldRead=new Set();
  const ordinarySingles=release.items.filter(row=>row.source_domain.startsWith("magazine-"));
  const historicApproved=release.items.find(row=>row.canonical_url===historic.canonical_url);
  assert.ok(historicApproved && historicApproved.catalog_source_id);
  const currentIndependent=release.items.filter(row=>
    row.source_domain==="independent-writer.example.org" && membership.has(row.canonical_url));
  assert.equal(currentIndependent.length,2);
  const approvedOthers=release.items.filter(row=>row!==historicApproved &&
    !ordinarySingles.includes(row) && !currentIndependent.includes(row) && membership.has(row.canonical_url));
  const omitted=release.items.find(row=>!membership.has(row.canonical_url));
  // This controlled backend order supplies both pages with real, sufficiently
  // diverse recommendations. A thin page would legitimately exclude even
  // the historical row after applying the actual denominator.
  const backendFirst=[...ordinarySingles.slice(0,27),...approvedOthers.slice(0,4),omitted];
  const backendNext=[historicApproved,...ordinarySingles.slice(27),...approvedOthers.slice(4),...currentIndependent];
  const olderCursor="pg.1.0123456789abcdef01234567."+backendFirst.length;
  const previousIndependent=release.items.filter(row=>
    row.source_domain==="independent-writer.example.org" && !membership.has(row.canonical_url),
  ).slice(0,2);
  assert.equal(previousIndependent.length,2);
  let lastPath, previousDaySnapshot=false;
  try {
    setClerkJwtVerifierForTests(async token=>({ok:token==="fixture-diversity",sub:"diversity-owner-fixture"}));
    setContainerFetchForTests(async req=>{
      const proof=existingOwnerReceipt(req,"Bearer fixture-diversity");
      if(proof) return proof;
      const endpoint=new URL(req.url);
      lastPath=endpoint.pathname;
      const filter=req.headers.get("X-ReaderPod-Discover-Window");
      const completed=filter?.split(",").flatMap((hash,i)=>oldRead.has(hash)?[i]:[]).join(",")||"-";
      const headers={...readPolicy,"X-ReaderPod-Discover-Completed-V3":completed};
      if(endpoint.pathname.endsWith("/top_picks"))return new Response(null,{status:204,headers});
      if(endpoint.pathname.endsWith("/feed")) return Response.json({sections:[]},{headers});
      assert.ok(endpoint.pathname.endsWith("/for_you"));
      const page=endpoint.searchParams.get("cursor")===olderCursor;
      const cards=page?previousDaySnapshot?[...backendNext,...previousIndependent]:backendNext:backendFirst;
      return Response.json({cards,next_cursor:page?null:olderCursor},{headers});
    });
    const get=path=>worker.fetch(new Request("https://api.example/v1/discover/"+path,{
      headers:{Authorization:"Bearer fixture-diversity"},
    }),f.env,context);
    const checked=async path=>{
      const response=await get(path);
      assert.equal(response.status,200, path);
      const json=await response.json();
      const keys=(json.cards??json.sections.flatMap(x=>x.cards)).map(x=>x.canonical_url);
      concentration(keys);
      assert.ok(keys.every(key=>membership.has(key)),path);
      return [json,keys];
    };
    const [home,ids]=await checked("feed?limit_per_section=20&top_reserve=1");
    assert.ok(ids.length>=20);
    assert.equal(home.top_pick_refill,undefined);
    oldRead.add(readingDigest(ids[0]));
    const [,refresh]=await checked("feed?limit_per_section=20&refresh=1");
    assert.ok(!refresh.includes(ids[0]));
    const [edge,first]=await checked("sections/top_picks?limit=50");
    assert.equal(lastPath,"/v1/discover/sections/top_picks");
    assert.ok(first.length>=20 && edge.next_cursor);
    let edgeNext=edge.next_cursor;
    const cursors=new Set(), edgeSeen=new Set(first);
    while(edgeNext) {
      assert.ok(!cursors.has(edgeNext) && cursors.size <= release.recommendations.keys.length);
      cursors.add(edgeNext);
      const [page,keys]=await checked("sections/top_picks?limit=50&cursor="+encodeURIComponent(edgeNext));
      for(const key of keys) {
        assert.ok(!edgeSeen.has(key),"opaque continuation must not repeat an article");
        edgeSeen.add(key);
      }
      assert.equal(page.continuation_state,page.next_cursor?"scan":"end");
      edgeNext=page.next_cursor;
    }
    const [pg,pgIds]=await checked("sections/for_you?limit=50");
    assert.equal(lastPath,"/v1/discover/sections/for_you");
    assert.equal(pg.next_cursor,olderCursor);
    const [pgRest,pgOther]=await checked("sections/for_you?limit=50&cursor="+encodeURIComponent(pg.next_cursor));
    assert.equal(pgRest.next_cursor,null);
    assert.equal(new Set([...pgIds,...pgOther]).size,pgIds.length+pgOther.length);
    assert.ok(pgOther.includes(historic.canonical_url));
    assert.ok(omitted && (await readingFilter(f.env))(omitted));

    // Same signed reader after the active publication cycle has expired (> 30h old),
    // before and after today's real slate. Yesterday's different two independent works
    // remain qualified in the body inventory and are explicitly offered by the projection.
    const raw=await f.read(DISCOVER_CATALOG_R2_KEY);
    const expiredCycle=new Date(Date.now()-32*3600_000).toISOString();
    const previousDay=new Date(Date.now()-2*86400_000).toISOString().slice(0,10);
    const previousKeys=previousIndependent.map(row=>row.canonical_url);
    const oldIndependent=release.recommendations.independent["independent-writer.example.org"];
    assert.ok(oldIndependent.every(key=>!previousKeys.includes(key)));
    await f.bucket.put(DISCOVER_CATALOG_R2_KEY,JSON.stringify({
      ...raw,daily_run_date:previousDay,generated_at:expiredCycle,run_completed_at:expiredCycle,
    }));
    await f.bucket.put(PUBLISHED_READING_KEY,JSON.stringify({
      ...release,daily_run_date:previousDay,generated_at:expiredCycle,run_completed_at:expiredCycle,
      recommendations:{
        day:previousDay,
        keys:release.recommendations.keys.filter(key=>!oldIndependent.includes(key)).concat(previousKeys),
        independent:{...release.recommendations.independent,"independent-writer.example.org":previousKeys},
      },
    }));
    oldRead.clear();
    previousDaySnapshot=true;
    const pgNextRoute="sections/for_you?limit=50&cursor="+encodeURIComponent(olderCursor);
    const indie = keys=>keys.filter(key=>new URL(key).hostname==="independent-writer.example.org");
    const [,waiting]=await checked(pgNextRoute);
    assert.ok(waiting.length>=20);
    assert.deepEqual(indie(waiting),[]);
    previousDaySnapshot=false;
    await f.bucket.put(DISCOVER_CATALOG_R2_KEY,JSON.stringify(raw));
    await f.bucket.put(PUBLISHED_READING_KEY,JSON.stringify(release));
    const [,currentDay]=await checked(pgNextRoute);
    assert.ok(indie(currentDay).length>0);
    assert.ok(new Set([...indie(waiting),...indie(currentDay)]).size<=2);
    // A malformed *present* current slate is not allowed to go down the
    // legacy recommendation path through any of the three public responses.
    await f.bucket.put(PUBLISHED_READING_KEY,JSON.stringify({
      ...release,recommendations:{...release.recommendations,keys:17},
    }));
    for(const route of ["feed","sections/top_picks?limit=50","sections/for_you?limit=50"]) {
      assert.equal((await get(route)).status,503,route);
    }
    await f.bucket.put(PUBLISHED_READING_KEY,JSON.stringify(release));
  } finally {
    setClerkJwtVerifierForTests(null);
    setContainerFetchForTests(null);
  }
  assert.equal(f.posts.length,0);
  assert.deepEqual(await f.read(base+"complete.json"),report);
  assert.deepEqual(await f.read(PUBLISHED_READING_KEY),release);
});

test("a list removal restores only a current active exact source", async () => {
  const { sourcePollingDisposition } = await import("../discover.ts");
  const domain = "journal.fixture.example";
  const source = Object.freeze({ domain, feedUrl: "https://feeds." + domain + "/rss", isActive: true });
  const active = Object.freeze({ is_active: true, is_withdrawn: false });
  const paused = Object.freeze({ is_active: false, is_withdrawn: false });
  const withdrawn = Object.freeze({ is_active: false, is_withdrawn: true });
  const approved = new Set([domain]), removed = new Set();
  assert.equal(sourcePollingDisposition(source, active, true, approved), "policy_hold");
  assert.equal(sourcePollingDisposition(source, active, true, removed), "active");
  assert.equal(sourcePollingDisposition({...source, domain: "display.fixture.example"}, active, true, approved), "policy_hold");
  assert.equal(sourcePollingDisposition({...source, feedUrl: "https://independent.fixture.example/rss"}, active, true, approved), "policy_hold");
  const neighbor = { ...source, domain: "not-"+domain, feedUrl: "https://not-"+domain+"/rss" };
  assert.equal(sourcePollingDisposition(neighbor, active, true, approved), "active");
  for (const policy of [approved, removed]) {
    assert.equal(sourcePollingDisposition(source, paused, true, policy), "paused");
    assert.equal(sourcePollingDisposition(source, withdrawn, true, policy), "withdrawn");
    assert.equal(sourcePollingDisposition(source, undefined, false, policy), "unverified");
    assert.equal(sourcePollingDisposition(source, active, false, policy), "unverified");
    assert.equal(sourcePollingDisposition({...source, isActive: false}, active, true, policy), "paused");
  }
  assert.deepEqual(active, { is_active: true, is_withdrawn: false });
});

test("ordinary scheduled polling will not use an incomplete or cached directory to grant a source", async t => {
  const f = await setup(t, []);
  const row = (slug, flags) => ({
    slug, name: "Synthetic journal " + slug, domain: slug+".fixture.example",
    feed_url: "https://"+slug+".fixture.example/rss", adapter: "rss",
    kind: "publisher", source_category: "traditional_media", ...flags,
  });
  const active = row("approved", {is_active: true, is_withdrawn: false});
  const paused = row("manual-pause", {is_active: false, is_withdrawn: false});
  const withdrawn = row("withdrawn", {is_active: false, is_withdrawn: true});
  const conflict = row("conflict", {is_active: true, is_withdrawn: false});
  const incompatibleAlias = {...conflict, feed_url: conflict.feed_url+"/", is_active:false};
  const missingLifecycle = row("missing-lifecycle", {is_active: true, is_withdrawn: false});
  const embedded = CURATED_DISCOVER_SOURCES.find(s => s.adapter === "rss" && s.isActive !== false);
  assert.ok(embedded, "fixture needs an independently known embedded feed");
  const requests = [];
  let stale = true;
  const baseFetch = globalThis.fetch;
  t.mock.method(globalThis, "fetch", async (input, init) => {
    const url = String(input);
    if (url.endsWith("/catalog/source-directory") || url.endsWith("/catalog/source-states")) {
      assert.equal(init.cache, "no-store");
      assert.equal(init.redirect, "manual");
      assert.equal(new Headers(init.headers).get("x-worker-secret"),"example");
      return url.endsWith("/source-directory")
        ? Response.json({sources:[active,paused,withdrawn,conflict,incompatibleAlias,missingLifecycle]},
          {headers:stale ? {Age:"1"} : {}})
        : Response.json({sources:[active,paused,withdrawn,conflict,incompatibleAlias,
          {feed_url:embedded.feedUrl, is_active:true, is_withdrawn:false}]});
    }
    if (url === active.feed_url) {
      requests.push(url);
      return new Response('<rss version="2.0"><channel><title>Empty Synthetic Journal</title></channel></rss>',
        {headers:{"content-type":"application/rss+xml"}});
    }
    if (url.includes(".fixture.example/") || url === embedded.feedUrl) {
      requests.push(url);
      throw Error("an unverified feed was attempted");
    }
    return baseFetch(input, init);
  });
  const run = () => refreshDiscoverCatalog(f.env, undefined, undefined, {dailyRunDate:day});
  await f.bucket.delete(marker);
  await assert.rejects(run, /free_refresh_directory_unavailable/);
  assert.deepEqual(requests, [], "old cache status cannot authorize any origin");
  assert.equal(await f.read(marker),undefined);
  stale = false;
  await run();
  assert.deepEqual(requests,[active.feed_url]);
  const receipt = await f.read(marker);
  assert.equal(receipt.collection_verified_empty,true);
  const reasons = reference => receipt.sourceSettlement.find(entry => entry.feedRef === readingDigest(reference))?.notAttempted;
  const reasonFor = domain => receipt.sourceSettlement.find(entry => entry.publisher === domain)?.notAttempted;
  assert.equal(reasonFor(paused.domain), "paused");
  assert.equal(reasonFor(withdrawn.domain), "withdrawn");
  assert.equal(reasonFor(conflict.domain), "paused");
  assert.equal(reasonFor(missingLifecycle.domain), "unverified");
  assert.equal(reasons(embedded.feedUrl), "unverified");
});

test("#341 scheduled refreshDiscoverCatalog restores policy-only exclusions without waking paused, withdrawn, or alias-vetoed sources", async t => {
  const f = await setup(t, []);
  const blockedDomain = "overlay-policy.fixture.example";
  const nextDay = new Date(Date.parse(day + "T00:00:00Z") + 86400_000).toISOString().slice(0, 10);
  const nextMarker = "discover/daily-run/v1/" + nextDay + ".json";
  const row = (slug, domain, feedUrl, flags) => ({
    slug, name: "Synthetic " + slug, domain, feed_url: feedUrl,
    adapter: "rss", kind: "publisher", source_category: "traditional_media", ...flags,
  });
  const activeMatched = row("active-matched", blockedDomain, "https://feeds." + blockedDomain + "/rss", { is_active: true, is_withdrawn: false });
  const activeByFeed = row("active-by-feed", "display-open.fixture.example", "https://syndication." + blockedDomain + "/feed", { is_active: true, is_withdrawn: false });
  const neighbor = row("neighbor-open", "neighbor-open.fixture.example", "https://neighbor-open.fixture.example/rss", { is_active: true, is_withdrawn: false });
  const manualPaused = row("manual-paused", blockedDomain, "https://" + blockedDomain + "/paused.xml", { is_active: false, is_withdrawn: false });
  const historicalPaused = row("historical-0016", blockedDomain, "https://" + blockedDomain + "/legacy-0016.xml", { is_active: false, is_withdrawn: false });
  const withdrawn = row("withdrawn-src", blockedDomain, "https://" + blockedDomain + "/withdrawn.xml", { is_active: false, is_withdrawn: true });
  const conflictActive = row("conflict-src", blockedDomain, "https://" + blockedDomain + "/conflict.xml", { is_active: true, is_withdrawn: false });
  const conflictPausedAlias = { ...conflictActive, feed_url: conflictActive.feed_url + "/", is_active: false };
  const rows = [activeMatched, activeByFeed, neighbor, manualPaused, historicalPaused, withdrawn, conflictActive, conflictPausedAlias];
  const initialSnapshot = rows.map(r => ({ feed_url: r.feed_url, is_active: r.is_active, is_withdrawn: r.is_withdrawn }));

  let requests = [];
  const rssFor = (title, link) => `<rss version="2.0"><channel><title>${title}</title><item><title>${title} Deep Report</title><link>${link}</link><description>Substantive independent reporting on public systems.</description><pubDate>${new Date().toUTCString()}</pubDate></item></channel></rss>`;
  const baseFetch = globalThis.fetch;
  t.mock.method(globalThis, "fetch", async (input, init) => {
    const url = String(input);
    if (url.endsWith("/catalog/source-directory")) return Response.json({ sources: rows });
    if (url.endsWith("/catalog/source-states")) {
      return Response.json({ sources: rows.map(r => ({ feed_url: r.feed_url, is_active: r.is_active, is_withdrawn: r.is_withdrawn })) });
    }
    if (url === activeMatched.feed_url || url === activeByFeed.feed_url || url === neighbor.feed_url) {
      requests.push(url);
      const itemHost = url === activeByFeed.feed_url ? activeByFeed.domain : url === activeMatched.feed_url ? activeMatched.domain : neighbor.domain;
      return new Response(rssFor("Feed " + itemHost, "https://" + itemHost + "/essays/story-1"), { headers: { "content-type": "application/rss+xml" } });
    }
    if (url.includes(".fixture.example/")) {
      requests.push(url);
      throw Error("ineligible fixture source was fetched: " + url);
    }
    return baseFetch(input, init);
  });

  // Pass 1: synthetic domain IN overlay -> both matching active sources held as policy_hold; neighbor still collected.
  await f.bucket.delete(marker);
  await refreshDiscoverCatalog(f.env, undefined, undefined, { dailyRunDate: day, ownerPaywallPolicy: new Set([blockedDomain]) });
  assert.deepEqual(requests, [neighbor.feed_url]);
  const day1Receipt = await f.read(marker);
  const day1Reason = feedUrl => day1Receipt.sourceSettlement.find(e => e.feedRef === readingDigest(feedUrl))?.notAttempted;
  assert.equal(day1Reason(activeMatched.feed_url), "policy_hold");
  assert.equal(day1Reason(activeByFeed.feed_url), "policy_hold");
  assert.equal(day1Reason(neighbor.feed_url), undefined);
  assert.equal(day1Reason(manualPaused.feed_url), "paused");
  assert.equal(day1Reason(historicalPaused.feed_url), "paused");
  assert.equal(day1Reason(withdrawn.feed_url), "withdrawn");
  assert.equal(day1Reason(conflictPausedAlias.feed_url), "paused");

  // Pass 2: synthetic domain REMOVED from overlay on next pass with ZERO lifecycle edits -> active sources restore automatically; paused/withdrawn/conflict stay off.
  requests = [];
  await refreshDiscoverCatalog(f.env, undefined, undefined, { dailyRunDate: nextDay, ownerPaywallPolicy: new Set() });
  assert.deepEqual(new Set(requests), new Set([activeMatched.feed_url, activeByFeed.feed_url, neighbor.feed_url]));
  const day2Receipt = await f.read(nextMarker);
  const day2Reason = feedUrl => day2Receipt.sourceSettlement.find(e => e.feedRef === readingDigest(feedUrl))?.notAttempted;
  assert.equal(day2Reason(activeMatched.feed_url), undefined);
  assert.equal(day2Reason(activeByFeed.feed_url), undefined);
  assert.equal(day2Reason(neighbor.feed_url), undefined);
  assert.equal(day2Reason(manualPaused.feed_url), "paused");
  assert.equal(day2Reason(historicalPaused.feed_url), "paused");
  assert.equal(day2Reason(withdrawn.feed_url), "withdrawn");
  assert.equal(day2Reason(conflictPausedAlias.feed_url), "paused");
  assert.deepEqual(rows.map(r => ({ feed_url: r.feed_url, is_active: r.is_active, is_withdrawn: r.is_withdrawn })), initialSnapshot);
});

test("#341 manual discover collection shares exact directory authority and restores paywall-only exclusions", async t => {
  const { currentManualDiscoverSources, captureManualDiscoverSource } = await import("../discover.ts");
  const f = await setup(t, []);
  const blockedDomain = "manual-overlay.fixture.example";
  const row = (slug, domain, feedUrl, flags) => ({
    slug, name: "Manual " + slug, domain, feed_url: feedUrl,
    adapter: "rss", kind: "publisher", source_category: "traditional_media", ...flags,
  });
  const activeMatched = row("m-matched", blockedDomain, "https://feeds." + blockedDomain + "/rss", { is_active: true, is_withdrawn: false });
  const activeByFeed = row("m-by-feed", "manual-open.fixture.example", "https://rss." + blockedDomain + "/feed", { is_active: true, is_withdrawn: false });
  const paused = row("m-paused", blockedDomain, "https://" + blockedDomain + "/paused", { is_active: false, is_withdrawn: false });
  const withdrawn = row("m-withdrawn", blockedDomain, "https://" + blockedDomain + "/withdrawn", { is_active: false, is_withdrawn: true });
  const conflict = row("m-conflict", blockedDomain, "https://" + blockedDomain + "/conflict", { is_active: true, is_withdrawn: false });
  const conflictAlias = { ...conflict, feed_url: conflict.feed_url + "/", is_active: false };
  const embedded = CURATED_DISCOVER_SOURCES.find(s => s.adapter === "rss" && s.isActive !== false);
  assert.ok(embedded);

  const directoryRows = [activeMatched, activeByFeed, paused, withdrawn, conflict, conflictAlias];
  const stateRows = [
    ...directoryRows.map(r => ({ feed_url: r.feed_url, is_active: r.is_active, is_withdrawn: r.is_withdrawn })),
    // Present in source-states ONLY, missing from source-directory (partial directory refresh must not grant embedded fallback!)
    { feed_url: embedded.feedUrl, is_active: true, is_withdrawn: false },
  ];
  let fetchedFeeds = [];
  const baseFetch = globalThis.fetch;
  t.mock.method(globalThis, "fetch", async (input, init) => {
    const url = String(input);
    if (url.endsWith("/catalog/source-directory")) return Response.json({ sources: directoryRows });
    if (url.endsWith("/catalog/source-states")) return Response.json({ sources: stateRows });
    if (url === activeMatched.feed_url || url === activeByFeed.feed_url) {
      fetchedFeeds.push(url);
      const itemHost = url === activeMatched.feed_url ? activeMatched.domain : activeByFeed.domain;
      return new Response(`<rss version="2.0"><channel><title>Manual Feed</title><item><title>Recovered Analysis Essay</title><link>https://${itemHost}/articles/recovered-1</link><pubDate>${new Date().toUTCString()}</pubDate></item></channel></rss>`, { headers: { "content-type": "application/rss+xml" } });
    }
    return baseFetch(input, init);
  });

  const held = new Set([blockedDomain]);
  const removed = new Set();
  const whileHeld = await currentManualDiscoverSources(f.env, held);
  assert.deepEqual(whileHeld, [], "blocked sources, paused/withdrawn/conflict, and missing-directory embedded fallback must all be excluded");

  const afterRemoved = await currentManualDiscoverSources(f.env, removed);
  assert.deepEqual(new Set(afterRemoved.map(r => r.source.feedUrl)), new Set([activeMatched.feed_url, activeByFeed.feed_url]));
  assert.ok(!afterRemoved.some(r => r.source.feedUrl === embedded.feedUrl), "missing-directory embedded fallback stays excluded");

  // Capturing with held policy refuses origin contact; capturing after removal succeeds automatically.
  const matchedRef = afterRemoved.find(r => r.source.feedUrl === activeMatched.feed_url).reference;
  assert.equal((await captureManualDiscoverSource(f.env, matchedRef, undefined, undefined, held)).outcome, "source_changed");
  assert.deepEqual(fetchedFeeds, []);
  const captured = await captureManualDiscoverSource(f.env, matchedRef, undefined, undefined, removed);
  assert.equal(captured.outcome, "captured");
  assert.equal(captured.items.length, 1);
  assert.deepEqual(fetchedFeeds, [activeMatched.feed_url]);
});
for (const saved of [false, true]) {
  test("mid-batch chunk checkpoint resume replays confirmed chunks without re-billing, saved=" + saved, async t => {
    const f = await setup(t, []);
    const source = {
      slug: "chunk-resume", domain: "chunk-resume.example.org", feedUrl: "https://chunk-resume.example.org/rss",
      adapter: "rss", name: "Synthetic Chunk Journal", topics: ["science"], kind: "publisher",
      isActive: true, qualityWeight: 0.8, dailyCandidateBudget: 10,
    };
    const urls = Array.from({ length: 350 }, (_, i) => "https://chunk-resume.example.org/articles/story-" + i);
    const rss = '<rss version="2.0"><channel><title>Synthetic Chunk Journal</title>' +
      urls.map((url, i) => "<item><title>Distinct deep study chapter " + i + "</title><link>" + url +
        "</link><description>Substantive independent synthesis chapter " + i + ".</description><pubDate>" +
        new Date(now).toUTCString() + "</pubDate></item>").join("") + "</channel></rss>";
    let originCalls = 0;
    const fetch1 = globalThis.fetch;
    t.mock.method(globalThis, "fetch", async (value, init) => {
      if (String(value) !== source.feedUrl) return fetch1(value, init);
      originCalls++;
      return new Response(rss, { headers: { etag: '"chunk-v1"', "content-type": "application/rss+xml" } });
    });
    const assessedCount = () => f.assessments.reduce((sum, state) => sum + Object.keys(state.articles).length, 0);
    const put = f.bucket.put.bind(f.bucket);
    const checkpointKey = "discover/acquisition/v1/feed-capture-current.json";
    let tripped = false;
    f.bucket.put = async (key, body, ...rest) => {
      if (key === checkpointKey && !tripped) {
        const parsed = JSON.parse(body);
        if (parsed.review?.rows?.length === 320) {
          tripped = true;
          if (saved) await put(key, body, ...rest);
          throw Error("mid_batch_chunk_1_ack_lost");
        }
      }
      return put(key, body, ...rest);
    };
    await assert.rejects(() => refreshDiscoverCatalog(f.env, undefined, [source], { dailyRunDate: day }), /mid_batch_chunk_1_ack_lost/);
    assert.equal(assessedCount(), 320, "chunks 0 and 1 (160+160) ran before interruption");
    assert.equal((await f.read(checkpointKey)).review.rows.length, saved ? 320 : 160);
    const resumed = await refreshDiscoverCatalog(f.env, undefined, [source], { dailyRunDate: day });
    assert.equal(originCalls, 1, "resumed run reuses checkpointed source capture without re-fetching origin");
    assert.equal(assessedCount(), saved ? 350 : 320 + 190,
      saved ? "all 320 confirmed items replayed; only final 30 assessed" : "chunk 0 (160) replayed with 0 spend; chunks 1+2 (190) resumed cleanly");
    assert.equal(resumed.items.length, 350);
    assert.ok(resumed.items.every(item => item.jev_assessed === true));
    assert.equal(resumed.feed_review_pending, 0);
    assert.equal(f.posts.length, 0);
  });
}

for (const mode of ["offline", "shutdown"]) {
  test("mid-batch " + mode + " restart replays confirmed review chunk without dispatching remaining rows", async t => {
    const f = await setup(t, []);
    const source = {
      slug: "replay-only", domain: "replay-only.example.org", feedUrl: "https://replay-only.example.org/rss",
      adapter: "rss", name: "Synthetic Replay Journal", topics: ["science"], kind: "publisher",
      isActive: true, qualityWeight: 0.8, dailyCandidateBudget: 10,
    };
    const urls = Array.from({ length: 200 }, (_, i) => "https://replay-only.example.org/articles/story-" + i);
    const rss = '<rss version="2.0"><channel><title>Synthetic Replay Journal</title>' +
      urls.map((url, i) => "<item><title>Distinct study report " + i + "</title><link>" + url +
        "</link><description>Detailed historical notes " + i + ".</description><pubDate>" +
        new Date(now).toUTCString() + "</pubDate></item>").join("") + "</channel></rss>";
    const fetch1 = globalThis.fetch;
    t.mock.method(globalThis, "fetch", async (value, init) => {
      if (String(value) !== source.feedUrl) return fetch1(value, init);
      return new Response(rss, { headers: { etag: '"replay-v1"', "content-type": "application/rss+xml" } });
    });
    const assessedCount = () => f.assessments.reduce((sum, state) => sum + Object.keys(state.articles).length, 0);
    const put = f.bucket.put.bind(f.bucket);
    const checkpointKey = "discover/acquisition/v1/feed-capture-current.json";
    let tripped = false;
    f.bucket.put = async (key, body, ...rest) => {
      if (key === checkpointKey && !tripped && JSON.parse(body).review?.complete) {
        tripped = true;
        throw Error("chunk_1_interrupted");
      }
      return put(key, body, ...rest);
    };
    await assert.rejects(() => refreshDiscoverCatalog(f.env, undefined, [source], { dailyRunDate: day }), /chunk_1_interrupted/);
    const beforeRestart = assessedCount();
    assert.equal(beforeRestart, 200);
    assert.equal((await f.read(checkpointKey)).review.rows.length, 160);
    if (mode === "offline") f.env.AI = undefined;
    else f.env.COST_KILL_SWITCH = "true";
    const resumed = await refreshDiscoverCatalog(f.env, undefined, [source], { dailyRunDate: day });
    assert.equal(assessedCount(), beforeRestart, "must not dispatch any new classifier call in " + mode + " mode");
    assert.equal(resumed.jev_total_assessed_count, 160, "all 160 confirmed chunk-0 rows are replayed");
    assert.equal(resumed.feed_review_pending, 40, "remaining 40 rows stay pending without data loss");
    if (mode === "shutdown") assert.equal(resumed.jev_last_error, "kill_switch_active");
  });
}


for (const pauseDays of [1, 2, 5])
test("#298 committed pending RSS survives a real pause without reviving withdrawn or reassigned identities, days=" + pauseDays, async t => {
  const f = await setup(t, []);
  f.env.JEV_MONTHLY_BUDGET_USD = "0";
  const row = slug => ({
    slug, name: "Synthetic " + slug, domain: slug + ".fixture.example",
    feed_url: "https://" + slug + ".fixture.example/rss", adapter: "rss", kind: "publisher",
    source_category: "traditional_media", is_active: true, is_withdrawn: false,
  });
  const resume = row("pause-resume");
  const withdrawn = row("pause-withdrawn");
  const replaced = row("pause-reassigned");
  const gone = row("pause-origin-gone");
  const steady = row("pause-control");
  const rows = [resume, withdrawn, replaced, gone, steady];
  const requests = new Set();
  let step = 0;
  const baseFetch = globalThis.fetch;
  t.mock.method(globalThis, "fetch", async (input, init) => {
    const url = String(input);
    if (url.endsWith("/catalog/source-directory") || url.endsWith("/catalog/source-states")) {
      return Response.json({ sources: rows });
    }
    const registered = rows.find(r => r.feed_url === url);
    if (!registered) return baseFetch(input, init);
    requests.add(url);
    if (step === 2) return new Response(null, { status: registered === gone ? 410 : 503 });
    const title = "Unique public systems research at " + registered.slug + " day " + step;
    const link = "https://" + registered.domain + "/essays/story-" + step;
    return new Response(`<rss version="2.0"><channel><title>${title}</title><item><title>${title}</title><link>${link}</link><description>Detailed synthetic science research summary for this distinct report.</description><pubDate>${new Date(now).toUTCString()}</pubDate></item></channel></rss>`,
      { headers: { "content-type": "application/rss+xml" } });
  });
  const dateAt = n => new Date(Date.parse(day) + n * 86_400_000).toISOString().slice(0, 10);
  const collect = n => refreshDiscoverCatalog(f.env, undefined, undefined, { dailyRunDate: dateAt(n), ownerPaywallPolicy: new Set() });
  const initial = await collect(0);
  assert.equal(initial.feed_review_pending, 5);
  const old = Object.fromEntries(initial.items.map(x => [x.source_domain, x.canonical_url]));
  assert.equal(Object.keys(old).length, 5);

  step = 1;
  for (const r of [resume, withdrawn, replaced, gone]) r.is_active = false;
  for (let dayNumber = 1; dayNumber <= pauseDays; dayNumber++) {
    requests.clear();
    const paused = await collect(dayNumber);
    assert.deepEqual([...requests], [steady.feed_url]);
    assert.ok(paused.items.every(x => x.source_domain === steady.domain));
    assert.equal(f.assessments.length, 0);
  }

  step = 2;
  requests.clear();
  gone.is_active = true;
  const missing = await collect(pauseDays + 1);
  assert.deepEqual(new Set(requests), new Set([gone.feed_url, steady.feed_url]));
  assert.equal(missing.items.some(x => x.canonical_url === old[gone.domain]), false);

  step = 3;
  requests.clear();
  resume.is_active = true;
  withdrawn.is_withdrawn = true;
  replaced.is_active = true;
  replaced.feed_url += "/different-publication";
  const latest = await collect(pauseDays + 2);
  assert.ok(requests.has(resume.feed_url) && requests.has(replaced.feed_url));
  assert.equal(requests.has(withdrawn.feed_url), false);
  const offered = latest.items.map(x => x.canonical_url);
  assert.equal(offered.filter(u => u === old[resume.domain]).length, 1);
  assert.equal(offered.includes(old[withdrawn.domain]), false);
  assert.equal(offered.includes(old[replaced.domain]), false);
  assert.equal(requests.has(gone.feed_url), true);
  assert.equal(offered.includes(old[gone.domain]), false, "persisted all-failed 410 cannot resurrect after a later 200");
  assert.ok(latest.items.some(x => x.source_domain === gone.domain), "later valid capture is not globally blocked");
  assert.ok(latest.items.some(x => x.source_domain === resume.domain && x.canonical_url !== old[resume.domain]));
});

for (const total of [699, 700, 701, 1051]) test(
  "rotation after " + total + " arrivals drains all unreviewed work without a second charge", async t => {
  const reviewed = Math.min(total, 700);
  const pending = total - reviewed;
  const f = await setup(t, []);
  const source = {
    slug: "large-tail", domain: "large-tail.example.org", feedUrl: "https://large-tail.example.org/rss",
    adapter: "rss", name: "Synthetic Large Archive", topics: ["science"], kind: "publisher",
    isActive: true, qualityWeight: 0.8, dailyCandidateBudget: 10,
  };
  const day1Urls = Array.from({ length: total }, (_, i) => "https://large-tail.example.org/articles/day1-" + i);
  const day2Urls = Array.from({ length: 5 }, (_, i) => "https://large-tail.example.org/articles/day2-" + i);
  let activeUrls = day1Urls;
  let feedVersion = 1;
  const fetch1 = globalThis.fetch;
  t.mock.method(globalThis, "fetch", async (value, init) => {
    if (String(value) !== source.feedUrl) return fetch1(value, init);
    const rss = '<rss version="2.0"><channel><title>Synthetic Large Archive</title>' +
      activeUrls.map((url, i) => "<item><title>Distinct archival essay " + url.split("/").at(-1) + " " + i +
        "</title><link>" + url + "</link><description>Substantive essay body summary " + i + ".</description><pubDate>" +
        new Date(Date.parse(now) - i * 60_000).toUTCString() + "</pubDate></item>").join("") + "</channel></rss>";
    return new Response(rss, { headers: { etag: '"tail-v' + feedVersion + '"', "content-type": "application/rss+xml" } });
  });
  const assessedCount = () => f.assessments.reduce((sum, state) => sum + Object.keys(state.articles).length, 0);

  const day1 = await refreshDiscoverCatalog(f.env, undefined, [source], { dailyRunDate: day });
  assert.equal(day1.item_count, total);
  assert.equal(day1.jev_total_assessed_count, reviewed);
  assert.equal(day1.feed_review_pending, pending);
  assert.equal(assessedCount(), reviewed);
  const outbox1 = await f.read("discover/pg_sync_outbox/" + encodeURIComponent("full:" + day) + ".json");
  assert.equal(outbox1.captured_items.length, total);

  // No original story appears on the second day.
  activeUrls = day2Urls;
  feedVersion = 2;
  const nextDay = new Date(Date.parse(day) + 86400000).toISOString().slice(0, 10);
  const day2 = await refreshDiscoverCatalog(f.env, undefined, [source], { dailyRunDate: nextDay });
  assert.equal(day2.items.length, pending + day2Urls.length);
  assert.equal(day2.jev_total_assessed_count, pending + day2Urls.length);
  assert.equal(day2.feed_review_pending, 0);
  assert.equal(assessedCount(), total + day2Urls.length);
});

test("701 active ordinary RSS sources visit every zero-allocation source and drain the 701st cleanly on 304", async t => {
  const f = await setup(t, []);
  const sources = Array.from({ length: 701 }, (_, i) => ({
    slug: "pub-" + i, domain: "pub-" + i + ".example.org", feedUrl: "https://pub-" + i + ".example.org/rss",
    adapter: "rss", name: "Synthetic Pub " + i, topics: ["science"], kind: "publisher",
    isActive: true, qualityWeight: 0.8, dailyCandidateBudget: 35,
  }));
  const seenRequests = new Map();
  const fetch1 = globalThis.fetch;
  t.mock.method(globalThis, "fetch", async (value, init) => {
    const url = String(value);
    if (!url.endsWith(".example.org/rss")) return fetch1(value, init);
    const domain = new URL(url).hostname;
    const tag = new Headers(init.headers).get("if-none-match");
    seenRequests.set(url, [...(seenRequests.get(url) ?? []), tag]);
    if (tag) return new Response(null, { status: 304 });
    return new Response(
      '<rss version="2.0"><channel><title>' + domain + "</title><item><title>Distinct study from " + domain +
      "</title><link>https://" + domain + "/articles/story-0</link><description>Substantive research note from " +
      domain + ".</description><pubDate>" + new Date(now).toUTCString() + "</pubDate></item></channel></rss>",
      { headers: { etag: '"' + domain + '"', "content-type": "application/rss+xml" } },
    );
  });
  const assessedCount = () => f.assessments.reduce((sum, state) => sum + Object.keys(state.articles).length, 0);

  const runToCompletion = async (runDate) => {
    let snap = await refreshDiscoverCatalog(f.env, undefined, sources, { dailyRunDate: runDate });
    let hops = 1;
    while (snap.collection_continuation_pending && hops < 20) {
      hops += 1;
      snap = await refreshDiscoverCatalog(f.env, undefined, sources, { dailyRunDate: runDate });
    }
    return { snap, hops };
  };

  const { snap: day1, hops: day1Hops } = await runToCompletion(day);
  assert.ok(day1Hops > 1, "701 active sources must yield cleanly across bounded subrequest continuations");
  assert.equal(seenRequests.size, 701, "zero-allocation 701st source must still be visited");
  assert.equal(day1.item_count, 701);
  assert.equal(day1.jev_total_assessed_count, 700);
  assert.equal(day1.feed_review_pending, 1);
  assert.equal(assessedCount(), 700);

  const nextDay = new Date(Date.parse(day) + 86400000).toISOString().slice(0, 10);
  const { snap: day2 } = await runToCompletion(nextDay);
  assert.equal(day2.item_count, 701);
  assert.equal(day2.jev_total_assessed_count, 701);
  assert.equal(day2.feed_review_pending, 0);
  assert.equal(assessedCount(), 701, "Day 2 assesses ONLY the 701st pending source on 304 replay");
  for (const src of sources) {
    assert.deepEqual(seenRequests.get(src.feedUrl), [null, '"' + src.domain + '"']);
  }
});

test("fair-share first-wave priority prevents a high-volume feed from starving quiet sources inside the 700-item pace", async t => {
  const f = await setup(t, []);
  const noisy = {
    slug: "noisy-wire", domain: "noisy-wire.example.org", feedUrl: "https://noisy-wire.example.org/rss",
    adapter: "rss", name: "Noisy Wire", topics: ["science"], kind: "publisher",
    isActive: true, qualityWeight: 0.95, dailyCandidateBudget: 35,
  };
  const quiet = Array.from({ length: 10 }, (_, i) => ({
    slug: "quiet-" + i, domain: "quiet-" + i + ".example.org", feedUrl: "https://quiet-" + i + ".example.org/rss",
    adapter: "rss", name: "Quiet Journal " + i, topics: ["science"], kind: "publisher",
    isActive: true, qualityWeight: 0.75, dailyCandidateBudget: 5,
  }));
  const fetch1 = globalThis.fetch;
  t.mock.method(globalThis, "fetch", async (value, init) => {
    const url = String(value);
    if (url === noisy.feedUrl) {
      const items = Array.from({ length: 720 }, (_, i) =>
        "<item><title>High volume wire report " + i + "</title><link>https://noisy-wire.example.org/articles/wire-" +
        i + "</link><description>Wire summary " + i + ".</description><pubDate>" +
        new Date(now).toUTCString() + "</pubDate></item>").join("");
      return new Response('<rss version="2.0"><channel><title>Noisy Wire</title>' + items + "</channel></rss>",
        { headers: { etag: '"noisy-v1"', "content-type": "application/rss+xml" } });
    }
    const q = quiet.find(s => s.feedUrl === url);
    if (q) {
      const items = Array.from({ length: 2 }, (_, i) =>
        "<item><title>Quiet essay " + q.slug + " " + i + "</title><link>https://" + q.domain + "/articles/q-" + i +
        "</link><description>Deep independent essay " + i + ".</description><pubDate>" +
        new Date(Date.parse(now) - 3600_000).toUTCString() + "</pubDate></item>").join("");
      return new Response('<rss version="2.0"><channel><title>' + q.name + "</title>" + items + "</channel></rss>",
        { headers: { etag: '"' + q.slug + '"', "content-type": "application/rss+xml" } });
    }
    return fetch1(value, init);
  });

  const day1 = await refreshDiscoverCatalog(f.env, undefined, [noisy, ...quiet], { dailyRunDate: day });
  assert.equal(day1.item_count, 740);
  assert.equal(day1.jev_total_assessed_count, 700);
  assert.equal(day1.feed_review_pending, 40);
  const quietAssessed = day1.items.filter(item => item.source_slug.startsWith("quiet-") && item.jev_assessed).length;
  assert.equal(quietAssessed, 20, "all 20 quiet-source items receive Day-1 review priority without starvation");
  const nextDay = new Date(Date.parse(day) + 86400000).toISOString().slice(0, 10);
  const day2 = await refreshDiscoverCatalog(f.env, undefined, [noisy, ...quiet], { dailyRunDate: nextDay });
  assert.equal(day2.jev_total_assessed_count, 740);
  assert.equal(day2.feed_review_pending, 0);
});

test("publication index unassessed backlog survives fresh-sample rotation until assessed", async t => {
  const { PUBLICATION_INDEXES } = await import("../publication-index.ts");
  const f = await setup(t, []);
  const originalAI = f.env.AI;
  f.env.AI = undefined;
  const index = { ...PUBLICATION_INDEXES[0], dailyCandidateBudget: 1 };
  const day1Links = Array.from({ length: 10 }, (_, i) => "https://www." + index.domain + "/world/index-day1-" + i);
  const day2Links = Array.from({ length: 2 }, (_, i) => "https://www." + index.domain + "/world/index-day2-" + i);
  let currentLinks = day1Links;
  const fetch1 = globalThis.fetch;
  t.mock.method(globalThis, "fetch", async (value, init) => {
    if (String(value) === index.feedUrl) {
      return Response.json({
        feed: currentLinks.map((uri, i) => ({
          post: {
            author: { handle: index.domain },
            record: { createdAt: now },
            embed: { external: { title: "Fictional publication index report " + uri.split("-").at(-1) + " " + i, uri } },
          },
        })),
      });
    }
    return fetch1(value, init);
  });

  const day1 = await refreshDiscoverCatalog(f.env, undefined, [index], { dailyRunDate: day });
  assert.equal(day1.items.length, 10);
  assert.equal(day1.feed_review_pending, 10);

  // Day 2 index rotates completely away from Day 1's 10 links; AI becomes available.
  currentLinks = day2Links;
  f.env.AI = originalAI;
  const nextDay = new Date(Date.parse(day) + 86400000).toISOString().slice(0, 10);
  const day2 = await refreshDiscoverCatalog(f.env, undefined, [index], { dailyRunDate: nextDay });
  assert.deepEqual(
    new Set(day2.items.map(item => item.canonical_url)),
    new Set([...day1Links, ...day2Links]),
    "unassessed publication index backlog must survive fresh-sample rotation",
  );
  assert.ok(day2.items.every(item => item.jev_assessed === true));
  assert.equal(day2.feed_review_pending, 0);
});

test("byte-clipped >4 MiB feed marks partial_feed, never advances ETag, and preserves previously captured items", async t => {
  const f = await setup(t, []);
  f.env.AI = undefined;
  const source = {
    slug: "clipped-feed", domain: "clipped-feed.example.org", feedUrl: "https://clipped-feed.example.org/rss",
    adapter: "rss", name: "Synthetic Clipped Feed", topics: ["science"], kind: "publisher",
    isActive: true, qualityWeight: 0.8, dailyCandidateBudget: 10,
  };
  const priorUrls = Array.from({ length: 3 }, (_, i) => "https://clipped-feed.example.org/articles/prior-" + i);
  const prefixUrl = "https://clipped-feed.example.org/articles/prefix-0";
  const observedTags = [];
  let mode = "complete";
  const fetch1 = globalThis.fetch;
  t.mock.method(globalThis, "fetch", async (value, init) => {
    if (String(value) !== source.feedUrl) return fetch1(value, init);
    observedTags.push(new Headers(init.headers).get("if-none-match"));
    if (mode === "complete") {
      const body = priorUrls.map((url, i) => "<item><title>Prior complete essay " + i + "</title><link>" + url +
        "</link><pubDate>" + new Date(now).toUTCString() + "</pubDate></item>").join("");
      return new Response('<rss version="2.0"><channel><title>Clipped Feed</title>' + body + "</channel></rss>",
        { headers: { etag: '"complete-v1"', "content-type": "application/rss+xml" } });
    }
    const clippedBody = '<rss version="2.0"><channel><title>Clipped Feed</title>' +
      "<item><title>Clipped prefix essay 0</title><link>" + prefixUrl + "</link><pubDate>" +
      new Date(now).toUTCString() + "</pubDate></item>" +
      "<item><title>Oversized tail item</title><description>" + "x".repeat(4 * 1024 * 1024) +
      "</description></item></channel></rss>";
    return new Response(clippedBody, { headers: { etag: '"clipped-v2"', "content-type": "application/rss+xml" } });
  });

  const on = offset => new Date(Date.parse(day) + offset * 86400000).toISOString().slice(0, 10);
  const first = await refreshDiscoverCatalog(f.env, undefined, [source], { dailyRunDate: on(0) });
  assert.deepEqual(new Set(first.items.map(i => i.canonical_url)), new Set(priorUrls));
  assert.equal((await f.read("discover/source-state/v1.json"))[source.slug].etag, '"complete-v1"');

  mode = "clipped";
  const partial = await refreshDiscoverCatalog(f.env, undefined, [source], { dailyRunDate: on(1) });
  assert.equal(partial.source_failures[source.slug], "partial_feed");
  assert.deepEqual(
    new Set(partial.items.map(i => i.canonical_url)),
    new Set([...priorUrls, prefixUrl]),
    "clipped feed preserves prior captured items alongside the usable complete prefix",
  );
  const clippedState = (await f.read("discover/source-state/v1.json"))[source.slug];
  assert.equal(clippedState.etag, undefined, "partial/clipped response must never advance ETag");
  assert.equal(clippedState.captureCoverage, undefined);

  mode = "complete";
  await refreshDiscoverCatalog(f.env, undefined, [source], { dailyRunDate: on(2) });
  assert.deepEqual(observedTags, [null, '"complete-v1"', null], "next poll after clipped feed does not send clipped ETag");
});

test("stale collector losing R2 CAS dispatches zero brand or author enrichment jobs", async t => {
  const f = await setup(t, []);
  f.env.PUBLISHER_BRAND_FIRECRAWL_ENABLED = "true";
  const source = {
    slug: "cas-race", domain: "cas-race.example.org", feedUrl: "https://cas-race.example.org/rss",
    adapter: "rss", name: "CAS Race Journal", topics: ["science"], kind: "publisher",
    isActive: true, qualityWeight: 0.8, dailyCandidateBudget: 5,
  };
  const fetch1 = globalThis.fetch;
  t.mock.method(globalThis, "fetch", async (value, init) => {
    if (String(value) !== source.feedUrl) return fetch1(value, init);
    return new Response(
      '<rss version="2.0"><channel><title>CAS Race Journal</title><item><title>Distinct study by named writer</title>' +
      '<link>https://cas-race.example.org/articles/race-0</link><dc:creator>Ada Lovelace</dc:creator>' +
      '<description>Detailed mathematical note.</description><pubDate>' + new Date(now).toUTCString() +
      "</pubDate></item></channel></rss>",
      { headers: { etag: '"cas-v1"', "content-type": "application/rss+xml" } },
    );
  });
  const write = f.bucket.put.bind(f.bucket);
  let winner;
  f.bucket.put = async (key, ...args) => {
    if (!winner && key === DISCOVER_CATALOG_R2_KEY) winner = await write(key, JSON.stringify({ winner: true }));
    return write(key, ...args);
  };
  await assert.rejects(() => refreshDiscoverCatalog(f.env, undefined, [source], { dailyRunDate: day }),
    /discover_capture_catalog_changed/);
  assert.equal(f.bucket.store.get(DISCOVER_CATALOG_R2_KEY), winner);
  assert.equal(f.tasks.length, 0, "losing CAS collector must not dispatch brand or author enrichment tasks");
});

for (const legacyHasResult of [true, false]) {
  test("legacy #323 in-flight checkpoint format upgrades cleanly, hasResult=" + legacyHasResult, async t => {
    const f = await setup(t, []);
    const source = {
      slug: "legacy-ckpt", domain: "legacy-ckpt.example.org", feedUrl: "https://legacy-ckpt.example.org/rss",
      adapter: "rss", name: "Legacy Checkpoint Journal", topics: ["science"], kind: "publisher",
      isActive: true, qualityWeight: 0.8, dailyCandidateBudget: 5,
    };
    const url = "https://legacy-ckpt.example.org/articles/legacy-0";
    const rss = '<rss version="2.0"><channel><title>Legacy Checkpoint Journal</title><item><title>Fictional legacy upgrade evidence</title>' +
      "<link>" + url + "</link><description>Legacy checkpoint transition report.</description><pubDate>" +
      new Date(now).toUTCString() + "</pubDate></item></channel></rss>";
    const fetch1 = globalThis.fetch;
    t.mock.method(globalThis, "fetch", async (value, init) => {
      if (String(value) !== source.feedUrl) return fetch1(value, init);
      return new Response(rss, { headers: { etag: '"legacy-v1"', "content-type": "application/rss+xml" } });
    });
    const checkpointKey = "discover/acquisition/v1/feed-capture-current.json";
    const put = f.bucket.put.bind(f.bucket);
    let intercepted = false;
    f.bucket.put = async (key, body, ...rest) => {
      if (key === checkpointKey && !intercepted && JSON.parse(body).review?.complete) {
        intercepted = true;
        const parsed = JSON.parse(body);
        const legacyPayload = {
          ...parsed,
          review: legacyHasResult
            ? { input: parsed.review.input, identities: ["legacy-id"], result: { rows: parsed.review.rows, metrics: parsed.review.metrics } }
            : { input: parsed.review.input, identities: ["legacy-id"] },
        };
        await put(key, JSON.stringify(legacyPayload), ...rest);
        throw Error("simulated_rollout_boundary");
      }
      return put(key, body, ...rest);
    };
    await assert.rejects(() => refreshDiscoverCatalog(f.env, undefined, [source], { dailyRunDate: day }), /simulated_rollout_boundary/);
    assert.equal(f.assessments.length, 1);
    const resumed = await refreshDiscoverCatalog(f.env, undefined, [source], { dailyRunDate: day });
    assert.equal(f.assessments.length, legacyHasResult ? 1 : 2);
    assert.equal(resumed.items[0].jev_assessed, true);
    assert.equal(resumed.feed_review_pending, 0);
  });
}

test("#814: former renewal windows cause zero requests and never change accepted body timestamps", async t => {
  t.mock.timers.enable({ apis: ["Date"], now: Date.parse(now) });
  const hour = 3600_000;
  const ages = [18 * hour - 1, 18 * hour, 24 * hour, 48 * hour - 1, 48 * hour];
  const from = await priorPool(t, ages.length);
  const f = await nextPool(t, from, 0);
  f.items.push(...from.f.items);
  f.snapshot.item_count = f.items.length;
  await f.save();
  const proofs = f.items.map(({ canonical_url }, i) => {
    const proof = f.bucket.store.get(readingKey(canonical_url));
    proof.uploaded = new Date(Date.now() - ages[i]);
    return [proof.etag, proof.uploaded.getTime()];
  });
  f.origin = () => new Response(null, { status: 503 });
  const jobs = await startFree(f);
  assert.deepEqual(jobs, []);
  for (const item of f.items) assert.equal(await f.read(base + "free/" + readingDigest(item.canonical_url)), undefined);
  assert.deepEqual(f.calls, []);
  await f.execute(cycle);
  const retained = f.items;
  const released = await f.read(PUBLISHED_READING_KEY);
  assert.deepEqual(released.items.map(item => item.id).sort(), retained.map(item => item.id).sort());
  for (const [i, item] of retained.entries()) {
    const proof = await f.bucket.get(readingKey(item.canonical_url));
    assert.deepEqual([proof.etag, proof.uploaded.getTime()], proofs[i]);
  }
  assert.deepEqual(f.posts, []);
});

test("P0-1: neither a 24h-old body nor a body past the former TTL triggers an inspection or a cleanup scan", async t => {
  const from = await priorPool(t, 2);
  const f = await nextPool(t, from, 0);
  const original = [];
  for (const [i,row] of from.f.items.entries()) {
    const key = readingKey(row.canonical_url);
    const proof = f.bucket.store.get(key);
    proof.uploaded = new Date(Date.now() - (i ? READING_TTL + 7200_000 : 24 * 3600_000));
    original.push([key, proof.etag, proof.uploaded.getTime()]);
    f.items.push(row);
  }
  f.snapshot.item_count = f.items.length;
  await f.save();
  const reads = [];
  for (const name of ["get","list","head"]) {
    const original = f.bucket[name].bind(f.bucket);
    f.bucket[name] = async (key,...rest) => {
      if ((key.prefix ?? key).startsWith("cache/discover-public/v1/")) reads.push([name,key]);
      return original(key,...rest);
    };
  }
  await f.start();
  await f.drain();
  assert.deepEqual(f.calls, []);
  assert.deepEqual(f.posts, []);
  assert.deepEqual(reads, []);
  for (const [key,etag,uploaded] of original) {
    const proof = f.bucket.store.get(key);
    assert.deepEqual([proof.etag,proof.uploaded.getTime()],[etag,uploaded]);
  }
});

test("first publication survives repeated hourly ticks, old work, missing bytes and a new edition without reinspection", async t => {
  const from = await priorPool(t, 2);
  const [old, missing] = from.prior.items;
  const f = await nextPool(t, from, 1);
  const fresh = f.items[0];
  const original = f.bucket.store.get(readingKey(old.canonical_url));
  original.uploaded = new Date(aged(40));
  await f.bucket.delete(readingKey(missing.canonical_url));
  f.items.push({ ...old, title: "Changed feed caption", jev_assessed_at: aged(40) }, missing);
  f.history.recent.push(article("retained-0"), article("retained-1"));
  await f.save();
  f.assessments.length = 0;
  const before = globalThis.fetch;
  const requests = [];
  t.mock.method(globalThis, "fetch", async (target, init) => {
    requests.push(String(target));
    return before(target, init);
  });
  for (const time of ["01:00", "02:00", "03:00"]) await scheduleDailyReading(f.env, clock(time));
  assert.deepEqual(requests, [], "no hourly sweep of the previous edition");
  await f.start();
  await f.drain();
  assert.deepEqual(f.calls, [fresh.canonical_url]);
  assert.deepEqual(f.posts, []);
  assert.deepEqual(f.assessments, []);
  assert.equal(f.pages.filter(r => r.lane === "verify").length, 0);
  const release = await f.read(PUBLISHED_READING_KEY);
  assert.equal(release.item_count, 3);
  for (const row of [old, missing]) assert.deepEqual(release.items.find(i => i.id === row.id), row);
  assert.equal(f.bucket.store.get(readingKey(old.canonical_url)), original);
  requests.length = 0;
  for (const time of ["06:00", "07:00", "08:00"]) await scheduleDailyReading(f.env, clock(time));
  for (const {canonical_url:url} of [old, missing]) {
    for (const context of ["reader", "import", "discover"]) {
      const response = await handleWebExtract(new Request("https://api.example/v1/extract", {
        method:"POST", body:JSON.stringify({url, context, force_refresh:true}),
      }), f.env);
      assert.equal(response.status, url === old.canonical_url ? 200 : 503);
      if (response.ok) assert.deepEqual(await response.json(), await original.json());
    }
  }
  assert.deepEqual(requests, [], "stored and missing articles cannot start a status, origin or provider request");
});

test("first publication withdrawal survives an empty pointer, a queued acquisition and later rediscovery", async t => {
  const f = await setup(t, ["withdrawn"]);
  const [job] = await startFree(f);
  const digest = readingDigest(f.items[0].canonical_url);
  await f.bucket.put(PUBLISHED_READING_KEY, JSON.stringify({
    ...f.snapshot, automated:true, items:[], item_count:0, withdrawn_article_digests:[digest],
  }));
  await f.execute(job.body);
  await f.execute(cycle);
  assert.deepEqual(f.calls, []);
  const result = await f.read(PUBLISHED_READING_KEY);
  assert.deepEqual(result.items, []);
  assert.deepEqual(result.withdrawn_article_digests, [digest]);
  assert.deepEqual(f.posts, []);
});

test("first publication blocks pending metadata and forced reclassification on a changed RSS entry", async t => {
  const from = await priorPool(t, 1);
  const old = from.prior.items[0];
  const f = await nextPool(t, from, 0);
  const source = { slug:"journal", domain:site, feedUrl:f.directory.feed_url, adapter:"rss", name:"Research Journal",
    topics:["science"], kind:"publisher", isActive:true, qualityWeight:0.8, dailyCandidateBudget:10 };
  const row = url => "<item><title>Changed astronomy evidence gathered by new observatories</title><link>" +
    url + "</link><description>Recent news from an astronomy journal reports measurements from new telescopes.</description></item>";
  const fresh = article("new-feed-work");
  f.feed = () => new Response('<rss version="2.0"><channel><title>Research Journal</title>' +
    row(old.canonical_url) + row(fresh.canonical_url) + "</channel></rss>", { headers:{"content-type":"application/rss+xml"} });
  const refreshed = await refreshDiscoverCatalog(f.env, undefined, [source], {dailyRunDate:day, enrichCovers:true});
  assert.equal(refreshed.jev_enriched_count, 1);
  assert.equal(f.assessments.flatMap(batch => Object.values(batch.articles)).length, 1);
  assert.ok(!f.tasks.some(task => task.body.kind === "discover_metadata_enrich" &&
    task.body.items.some(i => i.canonical_url === old.canonical_url)));
  const {handleDiscoverMetadataEnrichQueue} = await import("../discover-metadata.ts");
  let acknowledged = 0;
  await handleDiscoverMetadataEnrichQueue([{ body:{kind:"discover_metadata_enrich",run_date:day,batch_key:"prior",
    items:[{task_key:readingDigest(old.canonical_url),canonical_url:old.canonical_url,source_slug:old.source_slug}]},
    attempts:1, ack(){acknowledged++}, retry(){assert.fail("no retry for a published article");} }],f.env);
  assert.equal(acknowledged, 1);
  assert.deepEqual(f.calls, []);
});

test("chooseRecovery routes lawful WAF/bot/JS failures to Firecrawl and skips paid, 401/402/404 and short briefs", async t => {
  const f = await setup(t, [
    "waf-403", "cdn-520", "challenge", "spa-shell", "paid-ld", "http-401", "http-402", "http-404", "short-brief",
  ]);
  const plainPublic = `<!doctype html><html><head><title>Observatories</title></head><body><article><h1>Observatories</h1>${Array.from({ length: 22 }, (_, i) =>
    `<p>Observation ${i} describes the relationship between science and art. During the Renaissance many people studied how light changed with distance, time and the seasons.</p>`).join("")}</article></body></html>`;
  f.origin = (target) => {
    if (target.endsWith("/waf-403")) return new Response(null, { status: 403 });
    if (target.endsWith("/cdn-520")) return new Response(null, { status: 520 });
    if (target.endsWith("/challenge")) {
      return new Response("<html><head><title>Just a moment...</title></head><body>Enable JavaScript and cookies</body></html>", {
        status: 403, headers: { "content-type": "text/html" },
      });
    }
    if (target.endsWith("/spa-shell")) {
      return new Response(`<html><head><title>App</title><script src="/a.js"></script><script src="/b.js"></script><script src="/c.js"></script></head><body><div id="__next"></div><script>${"x".repeat(25_000)}</script></body></html>`, {
        headers: { "content-type": "text/html" },
      });
    }
    if (target.endsWith("/paid-ld")) return new Response(html(false, 12), { headers: { "content-type": "text/html" } });
    if (target.endsWith("/http-401")) return new Response(null, { status: 401 });
    if (target.endsWith("/http-402")) return new Response(null, { status: 402 });
    if (target.endsWith("/http-404")) return new Response(null, { status: 404 });
    if (target.endsWith("/short-brief")) {
      return new Response("<html><head><title>Brief</title></head><body><article><h1>Brief</h1><p>A complete short news brief summarizing today's filing in forty words.</p></article></body></html>", {
        headers: { "content-type": "text/html" },
      });
    }
    return new Response(plainPublic, { headers: { "content-type": "text/html" } });
  };
  f.scrape = (target) => Response.json({
    success: true,
    data: { metadata: { sourceURL: target, url: target, statusCode: 200 }, rawHtml: plainPublic },
  });
  await f.start();
  await f.drain();
  const r = await f.read(base + "complete.json");
  assert.equal(r.free.http_403, 1);
  assert.equal(r.free.http_520, 1);
  assert.equal(r.free.bot_challenge, 1);
  assert.equal(r.free.js_shell, 1);
  assert.equal(r.free.declared_paid, 1);
  assert.equal(r.free.http_401, 1);
  assert.equal(r.free.http_402, 1);
  assert.equal(r.free.http_404, 1);
  assert.equal(r.free.short_article, 1);
  assert.equal(r.qualified_gaps, 4);
  assert.deepEqual(r.recovery, { saved: 4 });
  assert.deepEqual(
    f.posts.map(u => u.split("/").at(-1)).sort(),
    ["cdn-520", "challenge", "spa-shell", "waf-403"],
  );
  const served = await f.read(PUBLISHED_READING_KEY);
  assert.deepEqual(
    served.items.map(x => x.canonical_url.split("/").at(-1)).sort(),
    ["cdn-520", "challenge", "spa-shell", "waf-403"],
  );
});

test("R2 proof metadata persists validated hero_image_url and published_at and hydrates newly published items", async t => {
  const f = await setup(t, ["free-hydrate", "keep-existing", "recovered-hydrate", "reject-bad-meta"]);
  f.items[0].cover_image_url = null;
  f.items[0].published_at = null;
  f.items[1].cover_image_url = "https://cdn.example.org/existing-cover.jpg";
  f.items[1].published_at = "2026-12-10T08:00:00.000Z";
  f.items[2].cover_image_url = null;
  f.items[2].published_at = null;
  f.items[3].cover_image_url = null;
  f.items[3].published_at = null;
  await f.save();

  const makePage = (headMeta) => `<!doctype html><html><head><title>Observatories</title>${headMeta}</head><body><article><h1>Observatories</h1>${Array.from({ length: 22 }, (_, i) =>
    `<p>Observation ${i} describes the relationship between science and art. During the Renaissance many people studied how light changed with distance, time and the seasons.</p>`).join("")}</article></body></html>`;

  const freeDoc = makePage(
    '<meta property="og:image" content="https://images.example.org/lead-1200x630.jpg">' +
    '<script type="application/ld+json">{"@type":"Article","datePublished":"2026-12-19T14:30:00Z"}</script>'
  );
  const badMetaDoc = makePage(
    '<meta property="og:image" content="https://images.example.org/favicon.ico">' +
    '<script type="application/ld+json">{"@type":"Article","datePublished":"2099-01-01T00:00:00Z"}</script>'
  );
  const recoveredDoc = makePage(
    '<meta property="og:image" content="https://images.example.org/recovered-hero-1200x630.jpg">' +
    '<script type="application/ld+json">{"@type":"Article","datePublished":"2026-12-21T09:15:00Z"}</script>'
  );

  f.origin = (target) => {
    if (target.endsWith("/recovered-hydrate")) return new Response(null, { status: 403 });
    if (target.endsWith("/reject-bad-meta")) return new Response(badMetaDoc, { headers: { "content-type": "text/html" } });
    return new Response(freeDoc, { headers: { "content-type": "text/html" } });
  };
  f.scrape = (target) => Response.json({
    success: true,
    data: { metadata: { sourceURL: target, url: target, statusCode: 200 }, rawHtml: recoveredDoc },
  });

  await f.start();
  await f.drain();

  const freeProof = f.bucket.store.get(readingKey(f.items[0].canonical_url));
  assert.equal(freeProof.customMetadata.hero_image_url, "https://images.example.org/lead-1200x630.jpg");
  assert.equal(freeProof.customMetadata.published_at, "2026-12-19T14:30:00.000Z");

  const badProof = f.bucket.store.get(readingKey(f.items[3].canonical_url));
  assert.equal(badProof.customMetadata.hero_image_url, undefined);
  assert.equal(badProof.customMetadata.published_at, undefined);

  const served = await f.read(PUBLISHED_READING_KEY);
  const bySlug = (slug) => served.items.find(x => x.canonical_url.endsWith("/" + slug));
  assert.equal(bySlug("free-hydrate").cover_image_url, "https://images.example.org/lead-1200x630.jpg");
  assert.equal(bySlug("free-hydrate").published_at, "2026-12-19T14:30:00.000Z");
  assert.equal(bySlug("keep-existing").cover_image_url, "https://cdn.example.org/existing-cover.jpg");
  assert.equal(bySlug("keep-existing").published_at, "2026-12-10T08:00:00.000Z");
  assert.equal(bySlug("recovered-hydrate").cover_image_url, "https://images.example.org/recovered-hero-1200x630.jpg");
  assert.equal(bySlug("recovered-hydrate").published_at, "2026-12-21T09:15:00.000Z");
  assert.equal(bySlug("reject-bad-meta").cover_image_url, null);
  assert.equal(bySlug("reject-bad-meta").published_at, null);
});
