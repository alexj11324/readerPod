import { existingOwnerReceipt } from "./authenticated-product-fixture.mjs";
import test from "node:test";
import assert from "node:assert/strict";
import worker, { DjangoBackendContainer, buildContainerForwardRequest, setClerkJwtVerifierForTests,
  setContainerFetchForTests } from "../index.ts";
import { Container } from "@cloudflare/containers";
import { revalidateArticles } from "../reading-catalog.ts";
import { READING_VERIFY_TRACE } from "../reading-verify-observation.ts";
import { PUBLISHED_READING_KEY, readingDigest, readingKey } from "../public-reading.ts";
import { servingFixture } from "./fixtures/serving-authority.mjs";

const home = "discover/feed?limit_per_section=8&top_reserve=1";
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
    async head(key) {
      return texts.has(key) ? { key, uploaded:new Date(now) } : null;
    },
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
    const proof=existingOwnerReceipt(req,bearer.Authorization);
    if (proof) return proof;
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
    const cards = items.slice(0,8);
    if (path === "/v1/discover/feed") {
      const window = req.headers.get("X-ReaderPod-Discover-Window");
      f.projected.push(window?.split(",") ?? []);
      return Response.json({sections:[{section_key:"for_you",cards}]},{headers:projection});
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
  f.request = async (path,headers = bearer,body) => {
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

test("current authority gates guest, signed and overlaid cards and reserve, not just Discover extract", async t => {
  const f = mounted(t);
  const ok = f.items.at(-1).canonical_url;
  const bad = f.items.slice(0,-1).map(i => i.canonical_url);
  const guest=await f.request(home,{});
  assert.equal(guest.status,401);
  assert.equal(guest.data.item_count,undefined);
  assert.equal((await f.request(home,bearer)).data.item_count,5);
  // Withdrawal, same-host source replacement, changed content, partial access.
  f.grant.rows.shift();
  f.grant.rows[0].source_id = f.grant.rows[1].source_id;
  f.grant.rows[1].title += " (changed)";
  f.grant.rows.splice(2,1);
  for (const headers of [bearer]) {
    for (const path of [home, "discover/sections/top_picks?limit=8","discover/sections/for_you?limit=8",
      "discover/related?topics=science"]) {
      const r = await f.request(path,headers);
      assert.equal(r.status,200,path);
      assert.match(r.headers.get("Cache-Control"),/no-store/);
      for (const url of bad) assert.ok(!JSON.stringify(r.data).includes(url),path+" must not leak a withheld candidate");
      if (path === home) {
        assert.equal(r.data.item_count,1);
        assert.deepEqual([...new Set(urls(r.data))],[ok],"the old, unchanged work can still be recommended");
      }
    }
  }
  assert.equal(f.snapshot.items.length,5);
  assert.equal(f.texts.size,5);
});

test("trusted public prose is never copied, re-fetched or admitted as a new visit after withdrawal",async t => {
  const f = mounted(t);
  const url = f.items[0].canonical_url;
  const saved = await f.request("library/imports", {...bearer,"Idempotency-Key":"approval-only"}, {
    url, saved_via:"manual", original_url:"https://different.example.org/fictional",
  });
  assert.equal(saved.status,201);
  assert.equal(f.copies[0].original_url,url,"the no-grant cached save binds the submitted URL, not client provenance");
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
  assert.equal((await f.request(home,{})).status,401);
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

test("a revoked first cohort advances by examined candidates, checks bounded authority and never leaks through old overlays", async t => {
  const f = mounted(t,213);
  const first = await f.request(home,{...bearer,[scan]:"start"});
  assert.equal(first.status,200);
  const initial = new Set(f.projected[0]);
  assert.equal(initial.size,96);
  f.grant.rows = f.grant.rows.filter(row => !initial.has(readingDigest(row.canonical_url)));
  const blocked = await f.request(home,{...bearer,[scan]:"start"});
  assert.equal(blocked.status,200);
  assert.equal(blocked.data.home_scan.state,"more");
  assert.deepEqual(urls(blocked.data),[]);
  assert.deepEqual(blocked.data.top_pick_refill,{order:[],cards:[]});
  const next = await f.request(home,{...bearer,[scan]:blocked.data.home_scan.next_cursor});
  assert.equal(next.status,200);
  assert.ok(urls(next.data).length > 0);
  for (const url of [...urls(next.data),...next.data.top_pick_refill.order]) assert.ok(!initial.has(readingDigest(url)));
  assert.deepEqual(f.grant.calls,[96,96,96],"never verify the full 213-item inventory for one signed window");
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
  const header = { [READING_VERIFY_TRACE]: forged, [READING_VERIFY_TRACE.replaceAll("-", "_")]: forged };
  const forwarded = buildContainerForwardRequest(new Request("https://reader.invalid/health", {headers:header}));
  for (const name of Object.keys(header)) assert.equal(forwarded.headers.get(name),null);
  assert.equal((await f.request(home,{...bearer,...header})).data.item_count, 2);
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
  const revoked = await f.request(home);
  assert.equal(revoked.status,200);
  assert.equal(revoked.data.item_count,0);
  assert.notEqual(observed[2].marker,observed[0].marker);
  assert.equal(revoked.headers.get(READING_VERIFY_TRACE),null);

  f.env.DJANGO_BACKEND = { __fetch:() => Promise.reject(Error("private fixture error text")) };
  const unavailable = await f.request(home);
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

test("servingAuthority shares one rss-only R2 read across mixed imported and daily lanes", async t => {
  const { servingAuthority } = await import("../serving-authority.ts");
  const { DISCOVER_CATALOG_R2_KEY } = await import("../discover-metadata.ts");
  const { sourceStateDigest } = await import("../discover.ts");
  const f = mounted(t, 2);
  const dailyItem = f.items[1];
  delete dailyItem.catalog_source_id;
  const feedUrl = `https://${dailyItem.source_domain}/feed.xml`;
  const sourceRow = {
    slug: dailyItem.source_slug,
    name: dailyItem.source_name,
    domain: dailyItem.source_domain,
    feed_url: feedUrl,
    adapter: "rss",
    source_category: "independent_blog",
    topics: ["science"],
    is_active: true,
    is_withdrawn: false,
  };
  dailyItem.daily_feed_key = sourceStateDigest({
    slug: sourceRow.slug,
    name: sourceRow.name,
    domain: sourceRow.domain,
    feedUrl,
    adapter: "rss",
    isActive: true,
  });
  let rssOnlyReads = 0;
  const origGet = f.env.CONTENT_BUCKET.get;
  f.env.CONTENT_BUCKET.get = async key => {
    if (key === "discover/rss-only/v1.json") {
      rssOnlyReads += 1;
      return { key, etag: '"e1"', json: async () => [] };
    }
    if (key === DISCOVER_CATALOG_R2_KEY) {
      return {
        key,
        etag: '"raw-1"',
        version: "v1",
        size: 100,
        uploaded: new Date(),
        json: async () => ({
          version: 1,
          generated_at: f.snapshot.generated_at,
          run_completed_at: f.snapshot.run_completed_at,
          daily_run_date: f.snapshot.daily_run_date,
          items: [dailyItem],
        }),
      };
    }
    return origGet(key);
  };
  const origCheck = f.check;
  f.check = (input, init) => {
    if (String(input).endsWith("/v1/discover/catalog/source-directory")) {
      return Response.json({ ok: true, sources: [sourceRow] });
    }
    return origCheck(input, init);
  };
  globalThis.fetch = async (input, init) => {
    const url = String(input);
    if (url.endsWith("/v1/discover/catalog/reading-candidates") || url.endsWith("/v1/discover/catalog/source-directory")) {
      return f.check(input, init);
    }
    f.unexpected++;
    throw Error("Unexpected fetch: " + url);
  };
  const check = await servingAuthority(f.env, f.snapshot, f.items);
  assert.ok(check);
  assert.equal(check(f.items[0]), true);
  assert.equal(check(f.items[1]), true);
  assert.equal(rssOnlyReads, 1, "mixed imported + daily authority lanes must share one per-request rss-only read");
});

test("signed-in Discover refresh succeeds via traced verify POST, invalid token fails 401 before catalog POST, and signed-out #307 init denies 401", async t => {
  const f = mounted(t, 4);
  const signedRefresh = await f.request("discover/feed?limit_per_section=8&refresh=1", bearer);
  assert.equal(signedRefresh.status, 200);
  assert.equal(signedRefresh.data.home_read_policy, "completed-v3");
  assert.equal(signedRefresh.headers.get("Cache-Control"), "private, no-store");
  assert.equal(signedRefresh.headers.get("Vary"), "Authorization");
  assert.equal(f.grant.calls.length, 1);

  let deniedBackendCalls = 0;
  setContainerFetchForTests(async () => {
    deniedBackendCalls++;
    return Response.json({ code: "unexpected_private_backend" }, { status: 500 });
  });
  const callsBeforeDenied = f.grant.calls.length;
  const invalidRefresh = await f.request("discover/feed?limit_per_section=8&refresh=1", {
    Authorization: "Bearer invalid-token",
  });
  assert.equal(invalidRefresh.status, 401);
  assert.equal(invalidRefresh.data.code, "UNAUTHORIZED");
  assert.equal(f.grant.calls.length, callsBeforeDenied, "invalid auth must fail closed before catalog verify POST");

  const signedOutInit = await f.request("users/session/initialize", {}, {});
  assert.equal(signedOutInit.status, 401);
  assert.deepEqual(signedOutInit.data, { code: "sign_in_required" });
  assert.equal(deniedBackendCalls, 0, "invalid refresh and signed-out setup do not reach Django");
});
