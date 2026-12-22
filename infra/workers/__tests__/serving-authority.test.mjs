import { existingOwnerReceipt } from "./authenticated-product-fixture.mjs";
import test from "node:test";
import assert from "node:assert/strict";
import worker, { buildContainerForwardRequest, setClerkJwtVerifierForTests,
  setContainerFetchForTests } from "../index.ts";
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

// Keep backend candidates and stale overlays independent of the official edition.
function withdraw(f, urls) {
  const removed = new Set(urls);
  f.snapshot.items = f.snapshot.items.filter(row => !removed.has(row.canonical_url));
  f.snapshot.item_count = f.snapshot.items.length;
  f.snapshot.withdrawn_article_digests = [...removed].map(readingDigest);
}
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
  const probes = [];
  const bucket = {
    async get(key) {
      const data = key === PUBLISHED_READING_KEY ? snapshot : texts.get(key);
      return data ? { key, uploaded:new Date(now), size:JSON.stringify(data).length, json:async () => structuredClone(data) } : null;
    },
    async head(key) {
      probes.push(key);
      return texts.has(key) ? { key, uploaded:new Date(now) } : null;
    },
    async list({prefix}) {
      probes.push(prefix);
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
    assert.deepEqual(probes,[],"display and opens never probe stored articles");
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
  // A changed directory is not an administrator withdrawal.
  f.grant.rows.shift();
  f.grant.rows[0].source_id = f.grant.rows[1].source_id;
  f.grant.rows[1].title += " (changed)";
  f.grant.rows.splice(2,1);
  assert.equal((await f.request(home,bearer)).data.item_count,5);
  withdraw(f, bad);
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
  assert.equal(f.snapshot.items.length,1);
  assert.deepEqual(f.grant.calls,[]);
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
  withdraw(f,[url]);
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

test("a failed publication read never uses a stale grant, while candidate outages have no effect", async t => {
  const f = mounted(t);
  const url = f.items[0].canonical_url;
  f.check = () => { assert.fail("never contact the old verification service"); };
  const open = () => f.request("extract",bearer,{url});
  assert.equal((await open()).status,200);
  const get = f.env.CONTENT_BUCKET.get;
  for (const kind of ["outage", "malformed", "withdrawal", "absent"]) {
    f.env.CONTENT_BUCKET.get = async key => {
      if (key !== PUBLISHED_READING_KEY) return get(key);
      if (kind === "outage") throw Error("unavailable");
      if (kind === "absent") return null;
      return { key, json:async () => kind === "malformed" ? { automated:true, items:null } :
        { ...f.snapshot, withdrawn_article_digests:[readingDigest(url)] } };
    };
    const status = kind === "withdrawal" ? 404 : 503;
    assert.equal((await open()).status,status);
    assert.equal((await f.save(url)).status,status);
    assert.equal((await f.event(url)).status,kind === "withdrawal" ? 409 : 503);
  }
  f.env.CONTENT_BUCKET.get = get;
  assert.equal((await open()).status,200);
  delete f.items[0].catalog_source_id;
  assert.equal((await open()).status,404,"a record without source identity is not a grant");
  assert.deepEqual(f.grant.calls,[]);
  assert.deepEqual(f.copies,[]);
  assert.deepEqual(f.writes,[]);
});

test("a revoked first cohort advances by examined candidates, checks bounded authority and never leaks through old overlays", async t => {
  const f = mounted(t,213);
  const first = await f.request(home,{...bearer,[scan]:"start"});
  assert.equal(first.status,200);
  const initial = new Set(f.projected[0]);
  assert.equal(initial.size,96);
  withdraw(f, f.items.filter(row => initial.has(readingDigest(row.canonical_url))).map(i => i.canonical_url));
  const blocked = await f.request(home,{...bearer,[scan]:"start"});
  assert.equal(blocked.status,200);
  assert.equal(blocked.data.home_scan.state,"more");
  assert.ok(urls(blocked.data).length > 0);
  const next = await f.request(home,{...bearer,[scan]:blocked.data.home_scan.next_cursor});
  assert.equal(next.status,200);
  assert.ok(urls(next.data).length > 0);
  for (const response of [blocked,next])
    for (const url of [...urls(response.data),...response.data.top_pick_refill.order]) assert.ok(!initial.has(readingDigest(url)));
  assert.deepEqual(f.grant.calls,[],"no per-card verification in either page");
});

test("foreground reads never issue a verification RPC and forwarded requests strip forged trace markers", async t => {
  const f = mounted(t,2);
  const events = t.mock.method(console,"info",()=>{});
  const forged = "12345678901234567890123456789012";
  const header = { [READING_VERIFY_TRACE]:forged, [READING_VERIFY_TRACE.replaceAll("-","_")]:forged };
  const forwarded = buildContainerForwardRequest(new Request("https://reader.invalid/health",{headers:header}));
  for (const name of Object.keys(header)) assert.equal(forwarded.headers.get(name),null);
  assert.equal((await f.request(home,{...bearer,...header})).data.item_count,2);
  assert.deepEqual(f.grant.calls,[]);
  assert.equal(events.mock.calls.length,0);
  const pending = structuredClone(f.items);
  f.grant.rows.length = 0;
  assert.equal((await revalidateArticles(f.env,f.snapshot.daily_run_date,pending)).size,0,
    "unpublished candidates still require positive membership");
  assert.deepEqual(f.grant.calls,[2]);
  const unchanged = await f.request(home);
  assert.equal(unchanged.status,200);
  assert.equal(unchanged.data.item_count,2);
  assert.equal(unchanged.headers.get(READING_VERIFY_TRACE),null);
  assert.deepEqual(f.grant.calls,[2]);
});

test("an authenticated first-admission reply must be bound to the exact source, article and uncached request", async t => {
  const f = mounted(t,3);
  const [a,b,c] = f.grant.rows;
  const page = items => ({items,scanned:items.length,next_cursor:""});
  const verify = () => revalidateArticles(f.env,f.snapshot.daily_run_date,f.items);
  f.check = (_,init) => {
    assert.equal(JSON.parse(init.body).purpose,undefined);
    return Response.json(page([a,{...b,source_id:c.source_id},{...c,canonical_url:a.canonical_url}]));
  };
  assert.deepEqual([...await verify()],[a.canonical_url]);
  for (const failure of [
    () => { throw Error("unreachable"); },
    () => new Response(null,{status:503}),
    () => Response.json(page([a]),{headers:{Age:"10"}}),
    () => Response.json(page([a,a])),
    () => Response.json(page([{...a,id:"6cf9353e-9013-4287-ab73-31f0673bb379"}])),
    () => new Response("broken"),
  ]) {
    f.check = failure;
    await assert.rejects(verify);
  }
});

test("mixed imported and daily articles use only the stored admission, including after an old assessment", async t => {
  const { servingAuthority } = await import("../serving-authority.ts");
  const f = mounted(t,2);
  const daily = f.items[1];
  delete daily.catalog_source_id;
  daily.daily_feed_key = readingDigest("fixture-feed");
  const prior = new Date(Date.now() - 35 * 86400000).toISOString();
  for (const row of f.items) row.jev_assessed_at = prior;
  const reads = [];
  const get = f.env.CONTENT_BUCKET.get;
  f.env.CONTENT_BUCKET.get = async key => { reads.push(key); return get(key); };
  const check = await servingAuthority(f.env,f.snapshot,f.items);
  assert.ok(check && f.items.every(check));
  assert.deepEqual(reads,[]);
  assert.equal((await f.request(home,bearer)).data.item_count,2);
  assert.ok(reads.includes(PUBLISHED_READING_KEY));
  assert.equal(reads.some(key => key.includes("catalog") || key.startsWith("cache/discover-public/")),false);
  for (const row of f.items) assert.equal((await f.request("extract",bearer,{url:row.canonical_url})).status,200);
  assert.deepEqual(f.grant.calls,[]);
});

test("signed-in Discover refresh needs no verify POST, invalid token fails 401 before catalog POST, and signed-out #307 init denies 401", async t => {
  const f = mounted(t, 4);
  const signedRefresh = await f.request("discover/feed?limit_per_section=8&refresh=1", bearer);
  assert.equal(signedRefresh.status, 200);
  assert.equal(signedRefresh.data.home_read_policy, "completed-v3");
  assert.equal(signedRefresh.headers.get("Cache-Control"), "private, no-store");
  assert.equal(signedRefresh.headers.get("Vary"), "Authorization");
  assert.equal(f.grant.calls.length, 0);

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
