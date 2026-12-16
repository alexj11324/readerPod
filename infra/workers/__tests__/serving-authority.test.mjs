import test from "node:test";
import assert from "node:assert/strict";
import worker, { DjangoBackendContainer, buildContainerForwardRequest, setClerkJwtVerifierForTests,
  setContainerFetchForTests } from "../index.ts";
import { Container } from "@cloudflare/containers";
import { revalidateArticles } from "../reading-catalog.ts";
import { READING_VERIFY_TRACE } from "../reading-verify-observation.ts";
import { PUBLISHED_READING_KEY, readingDigest, readingKey } from "../public-reading.ts";
import { servingFixture } from "./fixtures/serving-authority.mjs";

const home = "discover/feed?limit_per_section=20";
const scan = "X-ReaderPod-Discover-Scan";
const projection = { "X-ReaderPod-Discover-Policy":"completed-v3", "X-ReaderPod-Discover-Completed-V3":"-" };
const bearer = { Authorization:"Bearer clerk-local-fixture" };
const urls = data => (data.sections?.flatMap(section => section.cards) ?? data.cards)
  .map(card => card.canonical_url);

// Durable approval, current source and reader preferences are three separate
// decisions. Change just the second one and retain every old projection,
// body object and published URL, without triggering the scheduled sweep.
function mounted(t, count = 5) {
  const now = Date.now(), at = new Date(now).toISOString();
  const items = Array.from({length:count}, (_,i) => {
    const host = "journal-" + i + ".example.org";
    return { canonical_url:"https://" + host + "/articles/story-" + i,
      title:"The expansion of the universe and the work of observatories " + i,
      summary:"A study of the history of astronomy using independent observations of the night sky.",
      source_name:host, source_domain:host, source_slug:host, topics:["science"],
      author_name:"Jamie Doe", author_slug:"jamie-doe", detected_language:"en", content_kind:"article",
      published_at:new Date(now - (i === count-1 ? 320*86400000 : 5000+i*1000)).toISOString(),
      discovered_at:at, jev_assessed:true, jev_assessed_at:at, jev_triage_action:"pass",
      jev_content_format:"standalone_essay_or_report", quality_weight:0.8, reading_time_minutes:5,
      cover_image_url:null, word_count:288 };
  });
  const grant = servingFixture(items);
  const snapshot = { version:1, generated_at:at, run_completed_at:at, daily_run_date:at.slice(0,10),
    automated:true, podcast_sources_checked:true, items, item_count:count, synced_sources:count };
  const blocks = [0,1,2].map(position => ({ position, locator_id:"p"+position, block_type:"paragraph",
    plain_text:"This distinctive payload is protected at the serving boundary. ".repeat(12) }));
  const markdown_body = blocks.map(b => b.plain_text).join("\n\n");
  const texts = new Map(items.map(({canonical_url}) => [readingKey(canonical_url),
    {canonical_url, markdown_body, blocks, access_state:"public_full", quality_signals:{word_count:288}}]));
  const bucket = {
    async get(key) {
      const data = key === PUBLISHED_READING_KEY ? snapshot : texts.get(key);
      return data ? { key, uploaded:new Date(now), size:JSON.stringify(data).length, json:async () => structuredClone(data) } : null;
    },
    async head(key) { return texts.has(key) ? {key,uploaded:new Date(now)} : null; },
    async list({prefix}) {
      return { objects:[...texts.keys()].filter(key => key.startsWith(prefix)).map(key => ({key,uploaded:new Date(now)})),
        truncated:false };
    },
  };
  const env = { DISCOVER_AUTOMATIC_READING:"true", DISCOVER_PUBLIC_READING:"true", CONTENT_BUCKET:bucket, ...grant.env };
  const f = { items, grant, snapshot, texts, env, copies:[], writes:[], projected:[], unexpected:0, check:grant.verify };
  t.mock.method(globalThis, "fetch", async (input, init) => {
    if (String(input) !== grant.env.BACKEND_ORIGIN + "/v1/discover/catalog/reading-candidates") {
      f.unexpected++;
      throw Error("Unexpected origin/provider call");
    }
    return f.check(input,init);
  });
  setClerkJwtVerifierForTests(async token => token === "clerk-local-fixture"
    ? {ok:true,sub:"reader-fixture"} : {ok:false,reason:"invalid"});
  setContainerFetchForTests(async req => {
    const path = new URL(req.url).pathname;
    if (path === "/v1/library/imports") {
      f.copies.push(await req.json());
      return Response.json({deduplicated:false,import_job_id:"example"},{status:201});
    }
    if (path === "/v1/discover/reading-receipts-v1") {
      const record = await req.json();
      f.writes.push(record);
      return Response.json({accepted:true,event_type:record.event_type,session_id:record.session_id,
        content_source:"published_public_prose_v1"},{status:202,headers:projection});
    }
    if (path === "/v1/discover/catalog/viewport-history") {
      const raw=await req.text(), body=JSON.parse(raw);
      const selected=Array.from({length:body.cards.length},(_,i)=>i);
      const tail=[...body.preceding,...selected.map(i=>readingDigest("discover-publisher:"+body.cards[i].publisher).slice(0,32))].slice(-19);
      return Response.json({protocol:body.protocol,window:readingDigest(raw),selected,tail},
        {headers:{"Cache-Control":"private, no-store"}});
    }
    const cards = items.slice(0,8);
    if (path === "/v1/discover/feed") {
      const window = req.headers.get("X-ReaderPod-Discover-Window");
      f.projected.push(window?.split(",") ?? []);
      assert.equal(req.headers.get("X-ReaderPod-Discover-Projection"),"owner-window");
      return Response.json({sections:[],personalization_state:"cold_start_new_user",preferred_topics:[]}, {headers:{
        ...projection,"X-ReaderPod-Discover-Owner-Window":"owner-window-v1","X-ReaderPod-Discover-Excluded":"-",
        "X-ReaderPod-Discover-Read-History-Policy":"meaningful-v1","X-ReaderPod-Discover-Read-History-V1":"-",
      }});
    }
    if (req.headers.get("X-ReaderPod-Discover-Projection") === "completed") {
      return new Response(null,{status:204,headers:projection});
    }
    return Response.json({cards,items:cards,next_cursor:null},{headers:projection});
  });
  t.after(() => {
    setContainerFetchForTests(null);
    setClerkJwtVerifierForTests(null);
    assert.equal(f.unexpected,0,"checking a cached body never starts a new origin/provider call");
  });
  f.request = async (path,headers = {},body) => {
    const req = new Request("https://api.readerpod.app/v1/" + path, body
      ? {method:"POST",headers:{"Content-Type":"application/json",...headers},body:JSON.stringify(body)}
      : {headers});
    const result = await worker.fetch(req,env,{waitUntil(){}});
    return {status:result.status,headers:result.headers,data:await result.json()};
  };
  f.save = url => f.request("library/imports",{...bearer,"Idempotency-Key":"approval-only"},{url,saved_via:"manual"});
  f.event = url => f.request("discover/reading-events",bearer,{item_url:url,event_type:"completion",dwell_seconds:42});
  return f;
}

test("current authority gates signed Home and Related; retired and unsigned paths expose no cards", async t => {
  const f = mounted(t);
  const ok = f.items.at(-1).canonical_url;
  const bad = f.items.slice(0,-1).map(i => i.canonical_url);
  assert.equal((await f.request(home)).status,401);
  assert.equal((await f.request(home,bearer)).status,409,"known sparse is not a successful page");
  f.grant.rows.shift();
  f.grant.rows[0].source_id = f.grant.rows[1].source_id;
  f.grant.rows[1].title += " (changed)";
  f.grant.rows.splice(2,1);
  for (const path of [home, "discover/sections/top_picks?limit=8","discover/sections/for_you?limit=8",
    "discover/related?topics=science"]) {
    assert.equal((await f.request(path)).status,401);
  }
  for (const path of ["discover/sections/top_picks?limit=8","discover/sections/for_you?limit=8"]) {
    assert.equal((await f.request(path,bearer)).status,410);
  }
  const current=await f.request("discover/related?topics=science",bearer);
  assert.equal(current.status,200);
  assert.match(current.headers.get("Cache-Control"),/no-store/);
  for (const url of bad) assert.ok(!JSON.stringify(current.data).includes(url));
  assert.ok(JSON.stringify(current.data).includes(ok));
  const sparse=await f.request(home,bearer);
  assert.equal(sparse.status,409);
  assert.equal(sparse.data.code,"discover_insufficient_diversity");
  assert.equal(sparse.data.sections,undefined);
  assert.equal(f.snapshot.items.length,5);
  assert.equal(f.texts.size,5);
});

test("trusted public prose is never copied, re-fetched or admitted as a new visit after withdrawal",async t => {
  const f = mounted(t);
  const url = f.items[0].canonical_url;
  assert.equal((await f.save(url)).status,201);
  assert.equal(f.copies[0].preextracted_content.blocks.length,3);
  assert.equal((await f.event(url)).status,202);
  for (const context of ["discover","reader","import",undefined]) {
    const active = await f.request("extract",bearer,{url,context});
    assert.equal(active.status,200);
    assert.equal(active.headers.get("X-Discover-Reading"),"verified");
    assert.equal(active.data.blocks.length,3);
  }
  f.grant.rows.shift();
  for (const context of ["discover","reader","import",undefined]) {
    const denied = await f.request("extract",bearer,{url,context});
    assert.equal(denied.status,404);
    assert.equal(denied.headers.get("X-Discover-Reading"),"withheld");
    assert.equal(denied.data.code,"NO_PUBLIC_BODY");
    assert.equal(denied.data.blocks,undefined);
  }
  assert.equal((await f.save(url)).status,404);
  assert.equal((await f.event(url)).status,409);
  assert.equal(f.copies.length,1);
  assert.equal(f.writes.length,1,"do not erase or replay accepted history");
});

test("offline, stale, malformed and unrelated authority answers cannot renew an approval",async t => {
  const f = mounted(t);
  const url = f.items[0].canonical_url;
  const payload = {items:[f.grant.rows[0]],scanned:1,next_cursor:""};
  for (const failure of [
    () => { throw Error("unreachable"); },
    () => new Response(null,{status:503}),
    () => Response.json(payload,{headers:{Age:"7"}}),
    () => Response.json({...payload,items:[f.grant.rows[1]]}),
    () => Response.json({items:[...payload.items,...payload.items],scanned:2,next_cursor:""}),
    () => new Response("broken"),
  ]) {
    f.check = failure;
    for (const context of ["discover",undefined]) {
      const r = await f.request("extract",bearer,{url,context});
      assert.equal(r.status,503);
      assert.equal(r.headers.get("X-Discover-Reading"),"withheld");
      assert.equal(r.data.blocks,undefined);
    }
    assert.equal((await f.save(url)).status,503);
    assert.equal((await f.event(url)).status,503);
  }
  f.check = () => new Response(null,{status:503});
  assert.equal((await f.request(home)).status,401);
  assert.equal((await f.request(home,bearer)).status,503);
  f.check = f.grant.verify;
  assert.equal((await f.request("extract",bearer,{url})).status,200);
  delete f.items[0].catalog_source_id;
  const before = f.grant.calls.length;
  assert.equal((await f.request("extract",bearer,{url})).status,404);
  assert.equal(f.grant.calls.length,before,"no lookup by host for a legacy unbound body");
  assert.equal(f.copies.length,0);
  assert.equal(f.writes.length,0);
});

test("a revoked first cohort remains unserved; bounded frontier reaches the independent next rows", async t => {
  const f = mounted(t,213);
  const first = await f.request(home,{...bearer,[scan]:"start.lossless"});
  assert.equal(first.status,200);
  const initial = new Set(f.projected[0]);
  assert.equal(initial.size,96);
  f.grant.rows = f.grant.rows.filter(row => !initial.has(readingDigest(row.canonical_url)));
  let point="start.lossless", blockerPages=0, reached=false;
  while(point && blockerPages++<30){
    const page = await f.request(home,{...bearer,[scan]:point});
    assert.equal(page.status,200);
    for(const url of urls(page.data)) {
      assert.ok(!initial.has(readingDigest(url)));
      reached=true;
    }
    assert.equal(page.data.top_pick_refill,undefined);
    if(reached) break;
    assert.equal(page.data.home_scan.state,"more");
    point=page.data.home_scan.next_cursor;
  }
  assert(reached);
  assert(f.grant.calls.every(n=>n<=96),"never verify the full 213-item inventory");
});

test("foreground verification traces one primary RPC without accepting a caller marker or changing authority", async t => {
  const f = mounted(t, 2);
  delete f.env.BACKEND_ORIGIN;
  const events = t.mock.method(console, "info", () => {});
  const forged = "12345678901234567890123456789012";
  const observed = [];
  const fixed = new DjangoBackendContainer({}, f.env);
  // The shared test loader supplies a lightweight Container. Simulate its
  // existing one start hook and one target request, not a second transport.
  const prototype = Container.prototype;
  const restore = (name, previous) => previous
    ? Object.defineProperty(prototype, name, previous) : delete prototype[name];
  const previousFetch = Object.getOwnPropertyDescriptor(prototype, "fetch");
  const previousStart = Object.getOwnPropertyDescriptor(prototype, "onStart");
  t.after(() => { restore("fetch", previousFetch); restore("onStart", previousStart); });
  prototype.onStart = function() {};
  prototype.fetch = async function(req) {
    const body = await req.text();
    observed.push({ marker: req.headers.get(READING_VERIFY_TRACE), body: JSON.parse(body) });
    if (observed.length === 1) await this.onStart();
    return f.check(f.grant.env.BACKEND_ORIGIN + new URL(req.url).pathname, {
      method: req.method, redirect: req.redirect, headers:{"X-Worker-Secret": req.headers.get("X-Worker-Secret")}, body,
    });
  };
  f.env.DJANGO_BACKEND = { __fetch:req => fixed.fetch(req) };
  const header = { ...bearer, [READING_VERIFY_TRACE]: forged, [READING_VERIFY_TRACE.replaceAll("-", "_")]: forged };
  const forwarded = buildContainerForwardRequest(new Request("https://reader.invalid/health", {headers:header}));
  for (const name of [READING_VERIFY_TRACE,READING_VERIFY_TRACE.replaceAll("-","_")]) assert.equal(forwarded.headers.get(name),null);
  assert.equal((await f.request(home,header)).status,409);
  assert.equal(observed.length,1);
  assert.notEqual(observed[0].marker,forged);
  assert.match(observed[0].marker,/^[0-9a-f]{32}$/);
  assert.deepEqual(observed[0].body.ids,f.items.map(row => row.id));
  const taken = events.mock.calls.map(call => call.arguments[0]);
  assert.deepEqual(taken.map(e => [e.stage,e.outcome]),[
    ["worker","enter"],["container","enter"],["container","port_ready"],["container","reply"],["worker","reply"],
  ]);
  for (const e of taken) {
    assert.equal(e.event,"readerpod_reading_verify");
    assert.equal(e.trace,observed[0].marker);
    assert.ok(e.elapsed_ms >= 0);
    assert.deepEqual(Object.keys(e).sort(),["elapsed_ms","event","outcome","stage","trace",
      ...(e.outcome === "reply" ? ["status"] : [])].sort());
  }
  assert.ok(!JSON.stringify(taken).includes(f.items[0].id));
  assert.ok(!JSON.stringify(taken).includes(f.items[0].canonical_url));

  // Scheduled verification uses the same RPC but does not add diagnostics.
  assert.equal((await revalidateArticles(f.env, f.snapshot.daily_run_date, f.items)).size,2);
  assert.equal(observed.length,2);
  assert.equal(observed[1].marker,null);
  assert.equal(events.mock.calls.length,5);
  f.grant.rows.length = 0;
  const revoked = await f.request(home,bearer);
  assert.equal(revoked.status,200);
  assert.equal(revoked.data.item_count,0);
  assert.notEqual(observed[2].marker,observed[0].marker);
  assert.equal(revoked.headers.get(READING_VERIFY_TRACE),null);

  f.env.DJANGO_BACKEND = { __fetch:() => Promise.reject(Error("private fixture error text")) };
  const unavailable = await f.request(home,bearer);
  assert.equal(unavailable.status,503);
  const last = events.mock.calls.at(-1).arguments[0];
  assert.deepEqual([last.stage,last.outcome],["worker","failed"]);
  assert.ok(!JSON.stringify(last).includes("private fixture error text"));
});


test("physical retraction requires a typed current exact source+article revocation, not a normal omission", async t => {
  const { explicitlyRevokedArticles } = await import("../reading-catalog.ts");
  const f = mounted(t, 3);
  const [a,b,c] = f.grant.rows;
  const page = items => ({items, scanned:items.length, next_cursor:""});
  f.check = () => Response.json(page([a])); // older/unnegotiated service
  assert.equal((await explicitlyRevokedArticles(f.env,f.items)).size,0);
  f.check = () => new Response("unsupported", {status:422});
  assert.equal((await explicitlyRevokedArticles(f.env,f.items)).size,0);
  const headers = {"X-ReaderPod-Reading-Revocations":"v1","Cache-Control":"private, no-store"};
  f.check = (_,init) => {
    assert.equal(JSON.parse(init.body).purpose,"revocations");
    return Response.json(page([a,{...b,source_id:c.source_id},{...c,canonical_url:a.canonical_url}]),{headers});
  };
  const revoked = await explicitlyRevokedArticles(f.env,f.items);
  assert.deepEqual([...revoked],[f.items[0]]);
  f.check = () => Response.json(page([a]),{headers:{...headers,Age:"10"}});
  await assert.rejects(() => explicitlyRevokedArticles(f.env,f.items), /invalid_reading_catalog_verification/);
});
