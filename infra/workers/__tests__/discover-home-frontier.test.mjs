import {readHomeFrontier} from "../discover-home-frontier.ts";
import test from "node:test";
import assert from "node:assert/strict";
import worker, { setClerkJwtVerifierForTests, setContainerFetchForTests } from "../index.ts";
import { PUBLISHED_READING_KEY, READING_PREFIX, readingDigest, readingKey } from "../public-reading.ts";
import { servingFixture } from "./fixtures/serving-authority.mjs";

const artifact = "7".repeat(64);
const linkedRoute = "/v1/internal/users/session/initialize-v1";
const scan = "X-ReaderPod-Discover-Scan";
const allCards = body => body.sections.flatMap(section => section.cards).map(card => card.canonical_url);

function setup(t, count, samePublisher=false) {
  const now = Date.now();
  const stamp = new Date(now).toISOString();
  const items = Array.from({length:count}, (_,i) => {
    const host = "journal-" + (samePublisher ? 0 : i) + ".example.org";
    return {
      canonical_url:"https://" + host + "/articles/report-" + i,
      title:"The long history of ocean observatories and astronomical observations " + i,
      summary:"An independently reviewed fictional essay about science, public life, stars and time.",
      source_name:host, source_domain:host, source_slug:host, topics:[i%2 ? "science" : "history"],
      author_name:"Fixture " + i, author_slug:"fixture-" + i,
      detected_language:"en", content_kind:"article", quality_weight:.8, reading_time_minutes:4+i%12,
      cover_image_url:null, word_count:300,
      published_at:new Date(now-(i%3)*420*86400_000-i*20_000).toISOString(), discovered_at:stamp,
      jev_assessed:true, jev_assessed_at:stamp, jev_triage_action:"pass", jev_content_format:"standalone_essay_or_report",
    };
  });
  const grant = servingFixture(items);
  const snapshot = {
    version:1, generated_at:stamp, run_completed_at:stamp, daily_run_date:stamp.slice(0,10),
    automated:true, items, item_count:count, synced_sources:samePublisher?1:items.length,
  };
  const proofs = new Map(items.map(item => {
    const key = readingKey(item.canonical_url);
    return [key, {key, uploaded:new Date(now-1000)}];
  }));
  const storage = {heads:0, maxConcurrent:0, active:0, lists:0, bodyOutage:false, calls:new Map()};
  const env = {
    DISCOVER_AUTOMATIC_READING:"true", DISCOVER_PUBLIC_READING:"true", ...grant.env,
    RELEASE_PAIR_MODE:"artifact-v1", RELEASE_EXPECTED_DJANGO_ARTIFACT:artifact,
    CONTENT_BUCKET:{
      async get(key) { return key===PUBLISHED_READING_KEY ? {json:async()=>structuredClone(snapshot)} : null; },
      async head(key) {
        storage.heads++;
        storage.calls.set(key,(storage.calls.get(key)??0)+1);
        storage.active++;
        storage.maxConcurrent = Math.max(storage.maxConcurrent, storage.active);
        await Promise.resolve();
        storage.active--;
        if (storage.bodyOutage) throw Error("fixture proof temporarily unavailable");
        return proofs.get(key) ?? null;
      },
      async list({prefix}) {
        storage.lists++;
        assert.equal(prefix,READING_PREFIX);
        return {objects:[...proofs.values()],truncated:false};
      },
    },
  };
  const result = {env,items,snapshot,grant,storage,proofs,windows:[],outage:false,dismissed:{A:[],B:[]},
    allCompleted:false, completed:{A:new Set(),B:new Set()}, linkedChecks:0};
  t.mock.method(globalThis, "fetch", (url, init) => {
    if (result.outage) return Promise.resolve(new Response(null,{status:503}));
    return grant.verify(url,init);
  });
  setClerkJwtVerifierForTests(async token => /^synthetic-owner-[ABC]$/.test(token)
    ? {ok:true,sub:token} : {ok:false,reason:"invalid"});
  const scanWork=new Map();
  setContainerFetchForTests(async request => {
    const path=new URL(request.url).pathname;
    const pairedHeaders={"Cache-Control":"private, no-store","X-ReaderPod-Django-Artifact":artifact};
    assert.equal(request.headers.get("X-ReaderPod-Expected-Django-Artifact"),artifact);
    if(path===linkedRoute){
      result.linkedChecks++;
      const owner=request.headers.get("X-ReaderPod-Api-User-Id");
      assert.match(owner,/^synthetic-owner-[ABC]$/);
      assert.equal(request.headers.get("Authorization"),"Bearer "+owner);
      assert.equal(request.headers.get("X-Worker-Secret"),grant.env.WORKER_SHARED_SECRET);
      assert.equal(request.method,"POST");
      assert.equal(await request.text(),"{}");
      if(owner.endsWith("-C"))return Response.json({code:"account_initialization_unavailable"},{
        status:503,headers:{"Cache-Control":"private, no-store"},
      });
      return Response.json({policy:"readerpod-account-v1",ready:true},{headers:pairedHeaders});
    }
    if(path==="/v1/discover/catalog/viewport-history"){
      const raw=await request.text(),body=JSON.parse(raw);
      const offers=new Map(body.scan?.approved.map(offer=>[offer.ordinal,offer]));
      const proposed=body.scan ? body.scan.card_ordinals.map(ordinal=>offers.get(ordinal)) : body.cards;
      if(body.scan) assert.deepEqual(body.cards,[]);
      const selected=proposed.length>=20&&new Set(proposed.map(card=>card.publisher)).size===proposed.length
        ? proposed.map((_,i)=>i) : [];
      const tail=[...body.preceding,...selected.map(i=>readingDigest("discover-publisher:"+(proposed[i].publisher||"unknown")).slice(0,32))].slice(-19);
      let scan;
      if(body.scan){
        const w=body.scan;
        const lease=scanWork.get(w.lease)??{revision:0,seen:new Set(),carry:new Map(),reclaim:null,cycleIssued:0};
        assert.equal(w.revision,lease.revision);
        lease.revision++;
        const issued=selected.map(i=>proposed[i].ordinal);
        for(const ordinal of [...w.denied,...issued]){
          lease.seen.add(ordinal);
          lease.carry.delete(ordinal);
        }
        for(const row of w.approved)if(!lease.seen.has(row.ordinal))lease.carry.set(row.ordinal,row.publisher);
        const carry=[];
        for(const [ordinal,publisher] of [...lease.carry].sort((a,b)=>a[0]-b[0])){
          if(carry.some(pos=>lease.carry.get(pos)===publisher))continue;
          carry.push(ordinal);
          if(carry.length===20)break;
        }
        let finished=false;
        const remain=w.current_count-w.start-lease.seen.size;
        if(w.examined_through===w.current_count&&remain){
          let at=w.start;
          if(lease.reclaim){
            assert.equal(w.reclaim_start,lease.reclaim.start);
            at=lease.reclaim.end;
            lease.cycleIssued+=issued.length;
            if(at===w.current_count&&lease.cycleIssued){at=w.start;lease.cycleIssued=0;}
          }
          if(at<w.current_count){
            const end=Math.min(w.current_count,at+96-carry.length,96*(Math.floor(at/96)+1));
            const settled=[...lease.seen].filter(p=>Math.floor(p/96)===Math.floor(at/96))
              .reduce((mask,p)=>mask|(1n<<BigInt(p%96)),0n).toString(16).padStart(24,"0");
            lease.reclaim={start:at,end,settled};
          }else {finished=true;lease.reclaim=null;}
        }
        scanWork.set(w.lease,lease);
        scan={revision:lease.revision,examined_through:w.examined_through,carry,remaining:remain,finished,reclaim:lease.reclaim};
      }
      return Response.json({protocol:body.protocol,window:readingDigest(raw),selected,tail,...(scan?{scan}:{})},
        {headers:pairedHeaders});
    }
    assert.equal(path,"/v1/discover/feed");
    const actor=request.headers.get("Authorization").slice(-1);
    const window=(request.headers.get("X-ReaderPod-Discover-Window")||"").split(",").filter(Boolean);
    assert(window.length<=96&&new Set(window).size===window.length);
    result.windows.push(window);
    const done=window.flatMap((key,i)=>result.allCompleted||result.completed[actor].has(key)?[i]:[]);
    const headers = {...pairedHeaders,"X-ReaderPod-Discover-Policy":"completed-v3","X-ReaderPod-Discover-Completed-V3":done.join(",")||"-"};
    if (request.headers.get("X-ReaderPod-Discover-Projection")==="owner-window") {
      assert.equal(new URL(request.url).search,"");
      const muted = new Set(result.dismissed[actor].map(readingDigest));
      const hidden=window.flatMap((key,i)=>muted.has(key)?[i]:[]);
      if (!result.previousBackend) Object.assign(headers,{"X-ReaderPod-Discover-Owner-Window":"owner-window-v1",
        "X-ReaderPod-Discover-Excluded":hidden.join(",")||"-",
        "X-ReaderPod-Discover-Read-History-Policy":"meaningful-v1","X-ReaderPod-Discover-Read-History-V1":"-"});
      return Response.json({sections:[],personalization_state:"personalized",preferred_topics:["science"]},{headers});
    }
    return Response.json({sections:[],personalization_state:"personalized",dismissed_article_urls:result.dismissed[actor]},
      {headers});
  });
  t.after(()=>{
    setClerkJwtVerifierForTests(null);
    setContainerFetchForTests(null);
  });
  result.ask = async (value="start.lossless", actor="A", extra="") => {
    const response=await worker.fetch(new Request("https://api.example/v1/discover/feed?limit_per_section=20"+extra,{
      headers:{Authorization:"Bearer synthetic-owner-"+actor,[scan]:value},
    }),env,{waitUntil(){}});
    const body=await response.json();
    return {status:response.status,body};
  };
  return result;
}

for (const saturated of [false,true]) {
  test("Home bounded continuation never advances a scarce or unverified cohort: saturated=" + saturated, async t=>{
    const f=setup(t,saturated?39:193,saturated);
    f.completed.A.add(readingDigest(f.items[0].canonical_url));
    f.dismissed.A.push(f.items[3].canonical_url);
    const denied=f.items[7].canonical_url;
    f.grant.rows=f.grant.rows.filter(r=>r.canonical_url!==denied);
    f.proofs.delete(readingKey(f.items[12].canonical_url));
    f.proofs.get(readingKey(f.items[14].canonical_url)).uploaded = new Date(Date.now()-48*3600_000);
    if(saturated){
      const first=await f.ask(),repeat=await f.ask();
      for(const ret of [first,repeat]) {
        assert.equal(ret.status,409);
        assert.deepEqual(ret.body,{code:"discover_insufficient_diversity"});
      }
      assert.equal(f.storage.lists,0);
      return;
    }
    let point="start.lossless";
    let expectedNext=0, history=[];
    do{
      assert(expectedNext++<100);
      const before=f.storage.heads;
      const page=await f.ask(point);
      assert(f.storage.heads-before<=5*96);
      if(page.status===409){
        assert.deepEqual(page.body,{code:"discover_insufficient_diversity"});
        break;
      }
      assert.equal(page.status,200,JSON.stringify(page.body));
      assert.equal(page.body.home_read_policy,"completed-v3");
      assert.equal(page.body.home_history_policy,"meaningful-v1");
      for(const rail of page.body.sections)assert(rail.cards.length<=20);
      const next=page.body.home_scan.next_cursor;
      assert.equal(page.body.home_scan.state,next?"more":"end");
      assert.notEqual(next,point);
      if(next)assert(readHomeFrontier(next));
      history.push(...allCards(page.body));
      point=next;
    }while(point);
    const expected=f.items.filter((_r,i)=>![0,3,7,12,14].includes(i)).map(row=>row.canonical_url);
    assert.equal(new Set(history).size,history.length);
    assert(history.every(url=>expected.includes(url)));
    assert(expected.length-history.length<20,"a known-lawful remainder must remain reachable");
    assert(f.windows.every(window=>window.length<=96));
    assert.equal(f.storage.lists,0);
    assert(f.storage.maxConcurrent<=6);
    for(const url of history)assert(f.storage.calls.has(readingKey(url)),"delivered work had a current body proof");

  });
}

test("Home exact frontier scope, retry and predecessor refusal",async t=>{
  const f=setup(t,145);
  const denied=await f.ask("start.lossless","C");
  assert.deepEqual(denied,{status:503,body:{code:"account_initialization_unavailable"}});
  assert.equal(f.linkedChecks,1);
  assert.equal(f.windows.length+f.grant.calls.length+f.storage.heads+f.storage.lists,0);
  const legacy=await f.ask("start");
  assert.equal(legacy.status,400);
  assert.equal(legacy.body.code,"invalid_cursor");
  const first=await f.ask();
  assert.equal(first.status,200);
  const current=first.body.home_scan.next_cursor;
  assert.match(current,/^home\.2\./);
  const windows=f.windows.length;
  assert.equal((await f.ask(current,"B")).status,400);
  assert.equal((await f.ask(current,"A","&preferred_lang=zh")).status,400);
  const parts=current.split(".");
  parts[3]=(parts[3][0]==="0"?"1":"0")+parts[3].slice(1);
  assert.equal((await f.ask(parts.join("."))).status,400);
  assert.equal(f.windows.length,windows);
  f.previousBackend=true;
  assert.equal((await f.ask(current)).status,503,"a previous backend cannot sign an empty preference projection");
  f.previousBackend=false;
  f.outage=true;
  const timingOut=await f.ask(current);
  assert.equal(timingOut.status,503);
  assert.deepEqual(timingOut.body,{code:"discover_selection_unavailable"});
  f.outage=false;
  f.storage.bodyOutage=true;
  const bodyTimeout=await f.ask(current);
  assert.equal(bodyTimeout.status,503);
  assert.deepEqual(bodyTimeout.body,{code:"discover_selection_unavailable"});
  f.storage.bodyOutage=false;
  const next=await f.ask(current);
  const replay=await f.ask(current);
  assert.equal(next.status,200);
  assert.deepEqual(allCards(next.body),allCards(replay.body));
  assert.equal(next.body.home_scan.next_cursor,replay.body.home_scan.next_cursor);
  assert.equal(new Set([...allCards(first.body),...allCards(next.body)]).size,
    allCards(first.body).length+allCards(next.body).length);
  f.snapshot.generated_at=new Date(Date.parse(f.snapshot.generated_at)-1000).toISOString();
  assert.equal((await f.ask(current)).status,400);
  const other=await f.ask("start.lossless","B");
  assert.equal(other.status,200);
  assert(allCards(other.body).length>0);
});

test("Home lossless can advance over completed positions during a publication-verifier outage",async t=>{
  const f=setup(t,97);
  f.allCompleted=true;
  f.outage=true;
  const first=await f.ask();
  assert.equal(first.status,200);
  assert(!allCards(first.body).length);
  assert.equal(first.body.home_scan.state,"more");
  const next=await f.ask(first.body.home_scan.next_cursor);
  assert.equal(next.status,200);
  assert(!allCards(next.body).length);
  assert.deepEqual(next.body.home_scan,{state:"end",next_cursor:null});
});

test("one held Home pager reaches every mathematically presentable cohort across 5,001 candidates without listing the body directory", async t => {
  const f=setup(t,5001);
  const forAlice = f.items[0].canonical_url;
  const withdrawn = f.items[149].canonical_url;
  const absent = f.items[501].canonical_url;
  f.completed.A.add(readingDigest(forAlice));
  f.grant.rows=f.grant.rows.filter(row => row.canonical_url!==withdrawn);
  f.proofs.delete(readingKey(absent));
  let current="start.lossless", pages=0;
  const seen=new Set(), started=performance.now();
  while (current) {
    const before=f.storage.heads;
    const page=await f.ask(current,"A");
    if(page.status===409){
      assert.deepEqual(page.body,{code:"discover_insufficient_diversity"});
      break;
    }
    assert.equal(page.status,200,JSON.stringify(page.body));
    assert(f.storage.heads-before<=96);
    for (const url of allCards(page.body)) {
      assert(!seen.has(url));
      seen.add(url);
    }
    assert(++pages<600);
    current=page.body.home_scan.next_cursor;
    assert.equal(page.body.home_scan.state,current?"more":"end");
  }
  const expected=new Set(f.items.map(row=>row.canonical_url).filter(url=>![forAlice,withdrawn,absent].includes(url)));
  assert([...seen].every(url=>expected.has(url)));
  assert(expected.size-seen.size<20,"not an arbitrary cap or hidden tail");
  assert.equal(f.storage.lists,0);
  assert(f.storage.heads >= seen.size+1 && f.storage.heads<=expected.size+1);
  assert([...f.storage.calls.values()].every(n=>n===1));
  assert(f.windows.every(window=>window.length<=96));
  t.diagnostic(JSON.stringify({pool:f.items.length,pages,served:seen.size,bodyListCalls:f.storage.lists,
    bodyHeads:f.storage.heads,maxConcurrent:f.storage.maxConcurrent,localElapsedMs:Math.round(performance.now()-started)}));
});

test("Home uses a single full-pool editorial eligibility pass before the bounded owner window", async t => {
  const f=setup(t, 193);
  // An unapproved alias must veto the otherwise-approved sibling. Preserve
  // that exact result even while removing redundant full-pool filtering.
  const ambiguous=structuredClone(f.snapshot.items[0]);
  ambiguous.jev_assessed=false;
  ambiguous.jev_assessed_at=null;
  f.snapshot.items.push(ambiguous);
  let readsBeforeWindow=0;
  const get=f.env.CONTENT_BUCKET.get;
  f.env.CONTENT_BUCKET.get=async key=>{
    const object=await get(key);
    if (!object) return object;
    return {async json(){
      const snapshot=await object.json();
      for(const item of snapshot.items){
        const stamp=item.jev_assessed_at;
        Object.defineProperty(item,"jev_assessed_at",{
          enumerable:true,
          get(){
            if (f.windows.length===0 && stamp!==null) readsBeforeWindow++;
            return stamp;
          },
        });
      }
      return snapshot;
    }};
  };
  const response=await f.ask();
  assert.equal(response.status,200);
  assert.equal(readsBeforeWindow,193);
  assert(!f.windows[0].includes(readingDigest(ambiguous.canonical_url)));
  assert(!allCards(response.body).includes(ambiguous.canonical_url));
});

test("Django undo/reset cannot be re-hidden by a stale interaction mirror", async t => {
  const f=setup(t, 37);
  const card=f.items[0].canonical_url;
  const get=f.env.CONTENT_BUCKET.get;
  f.env.CONTENT_BUCKET.get=async key=>key.startsWith("discover/signals/") ?
    {json:async()=>({saved_urls:[],dismissed_urls:[card],topic_weights:{},source_weights:{},recent_urls:[]})}:get(key);
  const unhidden=await f.ask();
  assert.equal(unhidden.status,200);
  assert(allCards(unhidden.body).includes(card));
  f.dismissed.A.push(card);
  const hidden=await f.ask();
  assert.equal(hidden.status,200);
  assert(!allCards(hidden.body).includes(card));
});

test("sparse Home coalescing observes each current source and physical proof once per HTTP",async t=>{
  const f=setup(t,470);
  const now=Date.now();
  f.items.forEach((item,i)=>{item.published_at=new Date(now-i*600).toISOString()});
  f.grant.rows=f.grant.rows.filter(row=>{
    const position=Number(row.canonical_url.match(/report-(\d+)$/)[1]);
    return position<12||position>=325;
  });
  const verifyIds=new Map();
  const verifySizes=[];
  const prior=f.grant.verify;
  f.grant.verify=(url,init)=>{
    const {ids}=JSON.parse(init.body);
    verifySizes.push(ids.length);
    for(const id of ids)verifyIds.set(id,(verifyIds.get(id)??0)+1);
    return prior(url,init);
  };
  const response=await f.ask();
  assert.equal(response.status,200,JSON.stringify(response.body));
  const shown=allCards(response.body);
  assert(shown.length>=20);
  assert(verifySizes.length>=2,"more than one coalesced frame was checked");
  assert.equal(f.storage.lists,0);
  assert(verifySizes.every(n=>n<=96));
  assert([...verifyIds.values()].every(n=>n===1),"source checks must not repeat in one request");
  assert([...f.storage.calls.values()].every(n=>n===1),"body HEAD must not repeat in one request");
  t.diagnostic(JSON.stringify({verifySizes,authorityDistinct:verifyIds.size,
    bodyProofs:f.storage.heads,cards:shown.length}));

  const withdrawn=shown[0];
  const frozenId=f.items.find(row=>row.canonical_url===withdrawn).id;
  assert.equal(verifyIds.get(frozenId),1);
  f.grant.rows=f.grant.rows.filter(row=>row.canonical_url!==withdrawn);
  const fresh=await f.ask();
  assert.equal(fresh.status,200,JSON.stringify(fresh.body));
  assert(!allCards(fresh.body).includes(withdrawn),"a new request must honor newly denied current authority");
  assert.equal(verifyIds.get(frozenId),2,"a next request must freshly ask for this source");
  f.storage.bodyOutage=true;
  const unavailable=await f.ask();
  assert.equal(unavailable.status,503);
  assert.deepEqual(unavailable.body,{code:"discover_selection_unavailable"});
});

test("optional sparse current verification timeout preserves the exact resumable receipt",async t=>{
  const f=setup(t,470);
  const now=Date.now();
  f.items.forEach((item,i)=>{item.published_at=new Date(now-i*600).toISOString()});
  f.grant.rows=f.grant.rows.filter(row=>{
    const position=Number(row.canonical_url.match(/report-(\d+)$/)[1]);
    return position<12||position>=325;
  });
  const prior=f.grant.verify;
  let calls=0, aborted=false;
  f.grant.verify=(url,init)=>{
    if(++calls!==2) return prior(url,init);
    return new Promise((_resolve,reject)=>{
      const abort=()=>{
        aborted=true;
        reject(new DOMException("fixture optional authority unavailable","AbortError"));
      };
      if (init.signal.aborted) abort();
      else init.signal.addEventListener("abort",abort,{once:true});
    });
  };
  const pending=await f.ask();
  assert.equal(calls,2);
  assert(aborted);
  assert.equal(pending.status,200);
  assert.deepEqual(allCards(pending.body),[]);
  assert.equal(pending.body.home_scan.next_action,"manual");
  const opaque=pending.body.home_scan.next_cursor;
  const work=readHomeFrontier(opaque)?.work;
  assert.equal(work?.revision,1,"unknown optional work cannot commit or advance");
  assert(work.carry.length>0);
  const resumed=await f.ask(opaque);
  assert.equal(resumed.status,200,JSON.stringify(resumed.body));
  assert(allCards(resumed.body).length>=20);
  assert.equal(f.storage.lists,0);
});
