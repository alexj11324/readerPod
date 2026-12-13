import test from "node:test";
import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";
import { parseRssOrAtomFeed, assessCatalogBatch, buildSectionItems, handleDiscoverFeed, allocateDiscoverSourceCandidateBudgets, refreshDiscoverCatalog } from "../discover.ts";
import { runDailyReading, scheduleDailyReading, supplementalLimits } from "../daily-reading.ts";
import { DISCOVER_CATALOG_R2_KEY } from "../discover-metadata.ts";
import { PUBLISHED_READING_KEY, readingKey, readingFilter, firstPartyArticle, readingDigest } from "../public-reading.ts";
import { handleWebExtract } from "../extract.ts";
import { canReadLink } from "../reading-catalog.ts";
import worker from "../index.ts";

const day = new Date().toISOString().slice(0,10);
const now = new Date().toISOString();
const base = "discover/acquisition/v1/" + day + "/";
const plans = "ops/firecrawl-recovery/v1/" + day + "/";
const marker = "discover/daily-run/v1/" + day + ".json";
const clock = (time="05:00") => new Date(day+"T"+time+":00Z");
const context = {waitUntil(){}};
const site = "research-journal.example.org";
const article = (key, fields={}) => ({
  canonical_url:"https://"+site+"/articles/"+key,
  title:"The expansion of the universe and the work of observatories "+key,
  summary:"A study of the history of astronomy using independent observations of the night sky.",
  source_name:"Research Journal",source_domain:site,source_slug:"journal",
  topics:["science"],author_name:"Jamie Doe",author_slug:"jamie-doe",detected_language:"en",
  content_kind:"article", published_at:now,discovered_at:now,id:randomUUID(),source_id:randomUUID(),
  quality_weight:.8,reading_time_minutes:5,cover_image_url:null,word_count:0,
  ...fields,
});

function setupStore() {
  const store=new Map();
  let writes=0;
  return {store,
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
        if(!["discover_acquire","discover_cycle","discover_author_feed"].includes(body.kind))continue;
        let ack=false;
        await worker.queue({messages:[{body,attempts:1,ack(){ack=true;},retry(){assert.fail("unexpected retry "+body.kind+" "+body.stage);}}]},env,context);
        assert.ok(ack);
      }
    },
    async start(){
      await worker.scheduled({scheduledTime:clock().getTime(),cron:"0 5 * * *"},env,context);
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
    if(url==="https://backend.example/v1/discover/catalog/source-directory" ||
      url==="https://backend.example/v1/discover/catalog/source-states") {
      return Response.json({sources:f.unavailable?[]:[directory]});
    }
    if(url==="https://backend.example/v1/discover/catalog/reading-candidates"){
      assert.equal(init.method,"POST");
      assert.equal(init.headers["X-Worker-Secret"],"example");
      assert.equal(init.redirect,"manual");
      const r=JSON.parse(init.body);
      pages.push(r);
      if(history[r.lane]===null || (r.lane==="verify" && f.verifyDown))return new Response(null,{status:503});
      const rows=r.lane==="verify"?Object.values(history).flat().filter(x=>x&&r.ids.includes(x.id)):history[r.lane];
      const next = {priority:f.cursor, recent:f.recentCursor};
      return Response.json({items:rows,scanned:rows.length,next_cursor:next[r.lane]||""});
    }
    if(url===directory.feed_url && f.feed) return f.feed(init);
    if(url.startsWith("https://"+site+"/") || url.startsWith("https://www."+site+"/")){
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
  assert.equal(r.qualified_gaps,3);
  assert.deepEqual(r.recovery,{saved:2,still_restricted:1});
  assert.equal(r.reserved,3);
  assert.equal(r.history_reserved,1);
  assert.equal((await f.read("discover/acquisition/v1/progress.json")).cursors.priority,older.id);
  assert.equal(f.posts.length,3);
  assert.ok(f.posts.at(-1).endsWith("/render-older"));
  const served=await f.read(PUBLISHED_READING_KEY);
  assert.deepEqual(served.items.map(x=>x.canonical_url.split("/").at(-1)).sort(),["free","history","render","render-older","today"]);
  assert.equal(served.items.find(x=>x.id===older.id).published_at,older.published_at);
  const rising=buildSectionItems("rising",served.items,{nowMs:Date.now(),preferredTopics:new Set(),profile:null});
  assert.ok(rising.every(x=>x.item.published_at===now));
  assert.equal(rising.length,3);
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
  assert.equal(f.tasks.length,0);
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
  for(const overrides of [{FIRECRAWL_DAILY_ENABLED:"false"},{COST_KILL_SWITCH:"true"}]){
    await t.test(JSON.stringify(overrides),async context=>{
      const f=await setup(context,["free","render"]);
      Object.assign(f.env,overrides);
      await f.start();await f.drain();
      const r=await f.read(base+"complete.json");
      assert.equal(f.posts.length,0);
      assert.equal(r.published.articles,1);
      assert.equal(r.deferred,1);
    });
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
]) test("recent publisher allocation: "+scenario,async t=>{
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
  f.history.recent.push(article("arrival"));
  await f.start();
  await f.drain();
  const expected=expect?[site]:[];
  assert.deepEqual(f.pages.find(p=>p.lane==="recent").limited_domains??[],expected);
  assert.ok(f.pages.filter(p=>p.lane!=="recent").every(p=>!("limited_domains" in p)));
  assert.deepEqual((await f.read(base+"selection.json")).recent_limited_origins,expected);
  assert.deepEqual((await f.read(base+"complete.json")).recent_limited_origins,expected);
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
  f.items.push(article("podcast",{content_kind:"podcast_episode",published_at:aged(11)}));
  await f.save();
  const feed=await (await handleDiscoverFeed(new Request("https://api.example/v1/discover/feed"),f.env,context)).json();
  assert.equal(feed.item_count,5);
  const rising=feed.sections.find(s=>s.slug==="rising");
  assert.deepEqual(rising.cards.map(c=>c.canonical_url),[f.items[2].canonical_url]);
  const instant=Date.parse(now);
  const cut=new Date(instant-7*86400_000).toISOString();
  const entries=buildSectionItems("rising",[
    article("exact",{published_at:cut}),article("unknown",{published_at:null,acquisition_lane:"daily"}),
    article("historical",{acquisition_lane:"priority"}),article("current",{acquisition_lane:"recent"}),
  ],{nowMs:instant,preferredTopics:new Set(),profile:null});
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
  await scheduleDailyReading(f.env,clock("06:00"));
  assert.equal((await readingFilter(f.env))(f.items[0]),false);
  assert.equal(entry.etag,etag);
  assert.equal(f.calls.length,1);
  assert.deepEqual(f.posts,[]);
  assert.equal(f.tasks.length,0);
});

test("old receipts and expired cache entries expire separately from budget and summary records",async t=>{
  const f=await setup(t,["free"]);
  const old=dayRoot+aged(8).slice(0,10)+"/";
  const stale=readingKey("https://other.example/path");
  for(const k of [stale,old+"free/key",old+"selection.json",old+"complete.json",plans+"reservations.json"]){
    await f.bucket.put(k,k.endsWith("reservations.json")?"[]":"{}");
    f.bucket.store.get(k).uploaded=new Date(aged(8));
  }
  await f.start();await f.drain();
  for(const k of [stale,old+"free/key",old+"selection.json"])assert.equal(await f.read(k),undefined);
  assert.deepEqual(await f.read(old+"complete.json"),{});
  assert.deepEqual(await f.read(plans+"reservations.json"),[]);
  const current=f.bucket.store.get(readingKey(f.items[0].canonical_url));
  current.uploaded=new Date(aged(2));
  assert.equal((await readingFilter(f.env))(f.items[0]),false);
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
  assert.equal((await f.read(base+"complete.json")).published.articles,0);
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
    return new Response(body.slice(0,split)+"文".repeat(1_400_000)+body.slice(split));
  };
  await scheduleDailyReading(f.env,clock());
  await f.drain();
  assert.equal(runs(),1);
  assert.equal((await f.read(marker)).item_count,1);
  assert.equal((await f.read(base+"complete.json")).published.articles,1);
  assert.deepEqual(f.calls,[article("free").canonical_url]);
  assert.deepEqual(f.posts,[]);
});

test("simultaneous daily and quarter-hour triggers collect one real RSS feed, approve it, and serve refresh without new spend",async t=>{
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
    assert.ok(feed.sections.flatMap(s=>s.cards).length>0);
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

test("a new restriction at verification invalidates yesterday's proof before any paid attempt",async t=>{
  const f=await setup(t,["marked"]);
  const url=f.items[0].canonical_url;
  await f.bucket.put(readingKey(url),"{}");
  f.bucket.store.get(readingKey(url)).uploaded=new Date(aged());
  await startPaid(f);
  assert.equal(await f.bucket.get(readingKey(url)),null);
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
  assert.equal(f.tasks.length,3);
  assert.deepEqual(f.tasks.map(t=>t.delaySeconds),[0,0,300]);
  assert.equal(f.tasks.some(t=>JSON.stringify(t.body).includes("https")),false);
  await f.drain();
  await scheduleDailyReading(f.env,clock("04:15"));
  const r=await f.read(base+"author-summary.json");
  assert.equal(r.feeds,3);
  assert.equal(r.substack_feeds,2);
  assert.equal(r.accepted,3);
  assert.equal(rows.length,3);
  for(const b of rows){
    assert.equal(b.items.length,1);
    assert.ok(b.items[0].canonical_url.endsWith("/p/recent"));
    assert.equal(b.items[0].author_name,"Jamie Doe");
    assert.deepEqual(Object.keys(b.items[0]).sort(),["author_name","canonical_url","published_at","summary","title"]);
  }
  await scheduleDailyReading(f.env,clock("04:30"));
  assert.equal(f.tasks.length,0);
  assert.deepEqual(urls,f.channels.slice(0,3).map(c=>c.feed_url));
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
  assert.equal((await f.read("discover/author-feed-state/v1/"+ok.digest)).etag,"latest");
  assert.equal(await f.read("discover/author-feed-state/v1/"+invalid.digest),undefined);
  assert.deepEqual((await f.read(base+"author-summary.json")).outcomes,{processed:1,invalid_feed:1});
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
  await assert.rejects(()=>f.execute(ok.body),/author_intake_http_503/);
  await f.execute(ok.body,2);
  assert.equal(appends,2);
  assert.equal(await f.read("discover/author-feed-state/v1/"+ok.body.digest),undefined);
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

test("after acknowledgment an unchanged author feed reuses only its own validators",async t=>{
  const f=await setup(t,["free"]);
  f.env.DISCOVER_DAILY_AUTHOR_RSS="true";
  f.channels=[channel()];
  await scheduleDailyReading(f.env,clock("04:00"));
  const [{body}]=f.tasks;
  await f.bucket.put("discover/author-feed-state/v1/"+body.digest,JSON.stringify({etag:"old",modified:aged()}));
  f.poll=(_url,init)=>{
    assert.equal(init.headers.get("If-None-Match"),"old");
    assert.ok(init.headers.get("If-Modified-Since"));
    return new Response(null,{status:304});
  };
  await f.drain();
  await scheduleDailyReading(f.env,clock("04:15"));
  assert.deepEqual((await f.read(base+"author-summary.json")).outcomes,{unchanged:1});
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
