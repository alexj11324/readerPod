import { discoverOwnerPaywallHeld, validateOwnerPaywallProjection } from "../discover-owner-paywall.ts";
import test from "node:test";
import assert from "node:assert/strict";
import { CURATED_DISCOVER_SOURCES, mergeDiscoverSourceDirectories, sourceStateDigest } from "../discover.ts";
import { evaluatePaywallPolicy, KNOWN_PAYWALLED_DOMAINS } from "../extract.ts";
import { activeReadingSources, canConsiderDiscoverMetadata, canReadLink, currentReviewRows, scanCatalog } from "../reading-catalog.ts";

const old = [
  "wsj.com","washingtonpost.com","ft.com","economist.com","bloomberg.com","barrons.com",
  "theathletic.com","theinformation.com","newyorker.com","theatlantic.com","wired.com",
  "hbr.org","stratechery.com","nytimes.com","scmp.com","nikkei.com","caixin.com",
];
const overlaps = ["wsj.com","washingtonpost.com","ft.com","bloomberg.com","barrons.com","scmp.com"];
const ownerHeld = new Set(["ft.com", "washingtonpost.com", "wsj.com"]);
const policyEnv = {};
const sample = (domain, host=domain) => ({
  canonical_url: `https://${host}/article/longform-observation`,
  source_domain: host.replace(/^www\./, ""),
  title: "A long-form investigation of synthetic public data",
  content_kind: "article", rights_state: "metadata_only"
});

test("old extraction roster is unchanged; Discover metadata honors only the separate owner paywall hold", ()=>{
  assert.deepEqual([...KNOWN_PAYWALLED_DOMAINS],old);
  for (const host of old) {
    for (const hostname of [host, "www."+host, "edition."+host]) {
      const item = sample(host,hostname);
      assert.equal(discoverOwnerPaywallHeld(hostname),ownerHeld.has(host),hostname);
      assert.equal(canConsiderDiscoverMetadata(item,policyEnv),!ownerHeld.has(host),hostname);
      assert.equal(canReadLink(item,policyEnv),false,hostname);
      assert.notEqual(evaluatePaywallPolicy(item.canonical_url).decision,"open",hostname);
    }
  }
  assert.equal(evaluatePaywallPolicy("https://www.nytimes.com/article/example").decision,"allowlisted_paywall");
  const ordinary = sample("ordinary.example.org");
  assert.equal(canReadLink(ordinary,policyEnv),true);
  assert.equal(canConsiderDiscoverMetadata(ordinary,{EXTRACTION_DOMAIN_BLOCKLIST:"ordinary.example.org"}),false);
  assert.equal(canConsiderDiscoverMetadata({...ordinary,jev_triage_action:"suppress_from_discover"},policyEnv),false);
  assert.equal(canConsiderDiscoverMetadata({...ordinary,canonical_url:"https://ordinary.example.org/subscribe/example"},policyEnv),false);
  assert.equal(canConsiderDiscoverMetadata({...ordinary,canonical_url:"https://other.example.org/article/no-authority"},policyEnv),false);
  for (const hostname of ["apnews.com","bbc.com","cnn.com","axios.com","reuters.com","wired.com","newyorker.com","theatlantic.com","nytimes.com"]) {
    assert.equal(discoverOwnerPaywallHeld(hostname),false,hostname);
    assert.equal(canConsiderDiscoverMetadata(sample(hostname),policyEnv),true,hostname);
  }
  const wired = CURATED_DISCOVER_SOURCES.find(x=>x.domain==="wired.com");
  assert.notEqual(wired.isActive,false);
  assert.equal(wired.blockerNote,undefined);
  assert.match(wired.advisoryNote,/WIRED.*some links require/);
});

test("explicit current feed pauses preserve ordinary admission on neighboring endpoints",async()=>{
  const legacy=CURATED_DISCOVER_SOURCES.filter(x=>overlaps.includes(x.domain));
  assert.equal(new Set(legacy.map(x=>x.domain)).size,6);
  assert.ok(legacy.every(x=>x.isActive!==false));
  const fresh=overlaps.map((domain,i)=>({slug:`synthetic-${i}`,name:"Synthetic feed",domain,
    feed_url:`https://${domain}/identity-controlled-new-feed.xml`,is_active:true,is_withdrawn:false}));
  const paused=fresh.map((row,i)=>({...row,slug:"paused-"+i,feed_url:row.feed_url+"/paused",is_active:false}));
  const retired=fresh.map((row,i)=>({...row,slug:"retired-"+i,feed_url:row.feed_url+"/retired",is_withdrawn:true}));
  // Current operator states win even though embedded aliases no longer deny by host.
  const mirror=legacy.map(x=>({slug:x.slug,name:x.name,domain:x.domain,feed_url:x.feedUrl,is_active:false,is_withdrawn:false}));
  const merged=mergeDiscoverSourceDirectories(CURATED_DISCOVER_SOURCES,[...mirror,...fresh,...paused,...retired]);
  const current = new Map(merged.map(x=>[x.feedUrl,x.isActive]));
  for (const row of fresh) assert.equal(current.get(row.feed_url),true);
  for (const row of [...legacy,...paused,...retired]) assert.equal(current.get(row.feed_url??row.feedUrl),false);
  const orig=globalThis.fetch;
  let directoryRequests=0;
  globalThis.fetch=async (url,init)=>{
    assert.equal(url,"https://offline-backend.invalid/v1/discover/catalog/source-directory");
    assert.equal(init.headers["X-Worker-Secret"],"local-only");
    directoryRequests++;
    return Response.json({sources:[...mirror,...fresh,...paused,...retired]});
  };
  try {
    const env={WORKER_SHARED_SECRET:"local-only",BACKEND_ORIGIN:"https://offline-backend.invalid"};
    const admitted=await activeReadingSources(env);
    assert.equal(directoryRequests,1);
    const qualify=feed=>{
      const row=merged.find(x=>x.feedUrl===feed);
      const item={...sample(row.domain),source_slug:row.slug,daily_feed_key:sourceStateDigest(row)};
      return admitted(item,true) && canConsiderDiscoverMetadata(item,env);
    };
    for (const row of fresh) assert.equal(qualify(row.feed_url),!ownerHeld.has(row.domain),row.domain);
    for (const row of [...legacy,...paused,...retired]) assert.equal(qualify(row.feed_url??row.feedUrl),false);
    const first=merged.find(x=>x.feedUrl===fresh[0].feed_url);
    assert.equal(admitted({...sample(first.domain),source_slug:first.slug,daily_feed_key:"old-unbound-feed"},true),false);
  } finally {globalThis.fetch=orig;}
});

test("real sweep and verify RPC preserve ordinary metadata admission except the explicit owner paywall hold",async()=>{
  const orig=globalThis.fetch;
  const calls=[];
  const requestedIDs=[16,2,4,9].map(n=>`00000000-0000-4000-8000-${String(n).padStart(12,"0")}`);
  const expectedVerifyIDs=[16,4,9].map(n=>`00000000-0000-4000-8000-${String(n).padStart(12,"0")}`);
  let wrongResponse=false;
  globalThis.fetch = async (url,init)=>{
    assert.equal(url,"https://offline-backend.invalid/v1/discover/catalog/reading-candidates");
    const body=JSON.parse(init.body); calls.push(body);
    assert.deepEqual(old.filter(host=>body.exclude_domains.includes(host)),[]);
    const items=old.map((host,n)=>({
      id:`00000000-0000-4000-8000-${String(n+1).padStart(12,"0")}`,
      source_id:"00000000-0000-4000-8000-999999999999", ...sample(host),
      summary:"Synthetic catalog observation",source_name:"Synthetic source",topics:["science"]
    }));
    if(body.lane==="verify"){
      assert.deepEqual(body.ids,requestedIDs);
      const response=wrongResponse?[items[0]]:body.ids.map(id=>items.find(item=>item.id===id));
      return Response.json({items:response,next_cursor:"",scanned:response.length});
    }
    assert.equal(body.ids,undefined);
    return Response.json({items, next_cursor:"", scanned:items.length});
  };
  try {
    const env={WORKER_SHARED_SECRET:"local-only",BACKEND_ORIGIN:"https://offline-backend.invalid"};
    const scanned=await scanCatalog(env,"archive",{priority:"",archive:""},17);
    assert.equal(scanned.scanned,17);
    assert.deepEqual(scanned.items.map(it=>it.source_domain),old.filter(host=>!ownerHeld.has(host)));
    const verify=await currentReviewRows(env,requestedIDs);
    assert.deepEqual(verify.map(it=>it.id),expectedVerifyIDs);
    wrongResponse=true;
    await assert.rejects(currentReviewRows(env,requestedIDs),/unbound_review_row/);
    assert.deepEqual(calls.map(c=>c.lane),["archive","verify","verify"]);
    assert.ok(calls.every(c=>c.purpose==="metadata"));
  } finally {globalThis.fetch=orig;}
});


test("one projection owns canonical and subdomain matching; malformed projections fail closed",()=>{
  const owner=validateOwnerPaywallProjection({version:1,domains:["owned-policy.example"]});
  assert.ok(discoverOwnerPaywallHeld("Owned-Policy.Example.",owner));
  assert.ok(discoverOwnerPaywallHeld("edition.owned-policy.example",owner));
  assert.ok(!discoverOwnerPaywallHeld("owned-policy.example.attacker.invalid",owner));
  assert.ok(!discoverOwnerPaywallHeld("notowned-policy.example",owner));
  for (const value of [null,{}, {version:2,domains:[]},
    {version:1,domains:["https://some.example"]},{version:1,domains:["foo.example","foo.example"]},
    {version:1,domains:[],unapproved:[]},{version:1,domains:["foo.example\n"]}]) {
    assert.throws(()=>validateOwnerPaywallProjection(value),/invalid_discover_owner_paywall/);
  }
});

test("activeReadingSources enforces paywall overlay on enrolled feedUrl and restores only active sources on removal", async () => {
  const blockedDomain = "feed-host-overlay.example";
  const openDomain = "display-host-open.example";
  const activeFeedHosted = {
    slug: "active-feed-hosted", name: "Feed Hosted", domain: openDomain,
    feed_url: `https://feeds.${blockedDomain}/rss.xml`, is_active: true, is_withdrawn: false,
  };
  const pausedFeedHosted = {
    slug: "paused-feed-hosted", name: "Paused Hosted", domain: openDomain,
    feed_url: `https://feeds.${blockedDomain}/paused.xml`, is_active: false, is_withdrawn: false,
  };
  const withdrawnFeedHosted = {
    slug: "withdrawn-feed-hosted", name: "Withdrawn Hosted", domain: openDomain,
    feed_url: `https://feeds.${blockedDomain}/withdrawn.xml`, is_active: false, is_withdrawn: true,
  };
  const directory = [activeFeedHosted, pausedFeedHosted, withdrawnFeedHosted];
  const merged = mergeDiscoverSourceDirectories(CURATED_DISCOVER_SOURCES, directory);
  const orig = globalThis.fetch;
  globalThis.fetch = async () => Response.json({ sources: directory });
  try {
    const env = { WORKER_SHARED_SECRET: "local-only", BACKEND_ORIGIN: "https://offline-backend.invalid" };
    const heldPolicy = validateOwnerPaywallProjection({ version: 1, domains: [blockedDomain] });
    const removedPolicy = validateOwnerPaywallProjection({ version: 1, domains: [] });
    const itemFor = (feedUrl) => {
      const row = merged.find((s) => s.feedUrl === feedUrl);
      return { ...sample(row.domain), source_slug: row.slug, daily_feed_key: sourceStateDigest(row) };
    };
    const whileHeld = await activeReadingSources(env, new Set(), undefined, heldPolicy);
    assert.equal(whileHeld(itemFor(activeFeedHosted.feed_url), true), false);
    assert.equal(whileHeld(itemFor(pausedFeedHosted.feed_url), true), false);
    assert.equal(whileHeld(itemFor(withdrawnFeedHosted.feed_url), true), false);

    const afterRemoval = await activeReadingSources(env, new Set(), undefined, removedPolicy);
    assert.equal(afterRemoval(itemFor(activeFeedHosted.feed_url), true), true);
    assert.equal(afterRemoval(itemFor(pausedFeedHosted.feed_url), true), false);
    assert.equal(afterRemoval(itemFor(withdrawnFeedHosted.feed_url), true), false);
  } finally {
    globalThis.fetch = orig;
  }
});
