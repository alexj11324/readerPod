import assert from "node:assert/strict";
import test from "node:test";
import {
  buildDiscoverRecommendations, canonicalDiscoverPublisherHost, discoverExposureKey,
  discoverExposurePublisher, finalDiscoverRecommendations,
  ordinaryRecommendationPublishers, liveRecommendationKeys, readDiscoverRecommendationGate,
} from "../discover-exposure.ts";

const card = (domain, name, extra = {}) => ({ canonical_url: "https://" + domain + "/article/" + name, ...extra });
const rows = (n, prefix = "site") => Array.from({ length: n }, (_, i) => card(prefix + i + ".example", "x"));
const repeat = (domain, n) => Array.from({ length: n }, (_, i) => card(domain, i));
const day = "2026-12-16";
const normal = ordinaryRecommendationPublishers([
  {domain:"ordinary.example",sourceCategory:"traditional_media"},
  {domain:"blog.example",sourceCategory:"independent_blog"},
  {domain:"tracking.example",sourceCategory:"traditional_media",isLinkAggregator:true},
]);
const eligibleKey = row => discoverExposureKey(row);
const names = xs => xs.map(row => new URL(row.canonical_url).hostname);
const contains = (batch, row) => batch.keys.includes(eligibleKey(row));

test("single-publisher concentration, too little supply, and exactly 20 ordinary publishers", () => {
  assert.deepEqual(finalDiscoverRecommendations(repeat("ordinary.example", 50)), []);
  assert.deepEqual(finalDiscoverRecommendations(rows(19)), []);
  assert.deepEqual(finalDiscoverRecommendations([]), []);
  assert.deepEqual(finalDiscoverRecommendations(rows(20)), rows(20));
});

test("actual denominator: ordinary 2/40, Reuters 4/40, neither tier has a minimum", () => {
  const candidates = [...repeat("ordinary.example", 7), ...repeat("reuters.com", 18), ...rows(34)];
  const picked = finalDiscoverRecommendations(candidates);
  assert.equal(picked.length, 40);
  assert.equal(names(picked).filter(n=>n==="ordinary.example").length, 2);
  assert.equal(names(picked).filter(n=>n==="reuters.com").length, 4);
  assert.equal(finalDiscoverRecommendations(rows(40)).length,40);
  const allowed = new Set(candidates.map(eligibleKey));
  const afterRightsOrRead = picked.filter(row => !row.canonical_url.includes("site33.example"));
  const recapped = finalDiscoverRecommendations(afterRightsOrRead, allowed);
  assert.equal(recapped.length,37);
  assert.equal(names(recapped).filter(n=>n==="ordinary.example").length,1);
  assert.equal(names(recapped).filter(n=>n==="reuters.com").length,3);
  assert.ok(recapped.every(r=>afterRightsOrRead.includes(r)));
});

test("publisher identity comes from original article, not source_domain, adapter label or alias", () => {
  const alex = card("www.bbc.co.uk", "same", {source_domain:"newsletters.example"});
  const alexAlias = card("bbc.com", "same");
  assert.equal(eligibleKey(alex),eligibleKey(alexAlias));
  const c = [...repeat("reuters.com",3),...repeat("uk.reuters.com",5).map((r,i)=>card("uk.reuters.com","other"+i)),
    alex,alexAlias,...rows(35)];
  const selected = finalDiscoverRecommendations(c);
  assert.equal(selected.length,40);
  assert.equal(names(selected).filter(n=>n.endsWith("reuters.com")).length,4);
  assert.equal(names(selected).filter(n=>n.endsWith("bbc.co.uk")||n.endsWith("bbc.com")).length,1);
  assert.equal(new Set(selected.map(eligibleKey)).size, selected.length);
  const item = card("attacker.example","article",{source_domain:"reuters.com"});
  const denied = finalDiscoverRecommendations([item,item,...rows(18)]);
  assert.deepEqual(denied,[]);
});

test("same-day strict distinct-independent limit across refreshes, changing rank, withdrawal and retries", () => {
  const [a,b,c,d] = repeat("blog.example",4);
  const diverse = rows(40);
  const first = buildDiscoverRecommendations([a,b,c,d,...diverse],day,normal);
  const prior = structuredClone(first);
  assert.equal(first.keys.length,42);
  assert.deepEqual(first.independent["blog.example"],[a,b].map(eligibleKey));
  assert.ok(!contains(first,c));
  const refreshed = buildDiscoverRecommendations([c,d,b,...diverse],day,normal,first);
  assert.deepEqual(refreshed.independent["blog.example"],[a,b].map(eligibleKey));
  assert.equal(refreshed.keys.length,41);
  assert.ok(!contains(refreshed,c) && contains(refreshed,b));
  assert.deepEqual(first,prior);
  const afterDirectoryEdit = buildDiscoverRecommendations([c,d,b,...diverse],day,new Set(["blog.example"]),first);
  assert.deepEqual(afterDirectoryEdit,refreshed);
  const newer = buildDiscoverRecommendations([c,d,a,...diverse],"2026-12-17",normal,first);
  assert.deepEqual(newer.independent["blog.example"],[c,d].map(eligibleKey));
  assert.equal(newer.keys.length,42);
  const afterNewDay = buildDiscoverRecommendations([a,...diverse],"2026-12-18",normal,newer);
  assert.ok(contains(afterNewDay,a));  // Old work, still eligible and not completed.
  assert.ok(contains(first,a));        // Earlier history was not changed.
});

test("substack tenants are independent publishers, source transport is not an ordinary-media designation", () => {
  const list = [...repeat("writer.substack.com",8), ...repeat("other.substack.com",8),
    ...repeat("tracking.example",5),...rows(40)];
  const out = buildDiscoverRecommendations(list,day,normal);
  for (const pub of ["writer.substack.com","other.substack.com","tracking.example"]) {
    assert.equal(out.independent[pub].length,2);
    assert.equal(out.keys.filter(s=>new URL(s).hostname===pub).length,2);
  }
});

test("no catalog cutoff: over 2500 distinct qualified publishers remain recommendable", () => {
  const all = rows(2600);
  assert.equal(buildDiscoverRecommendations(all,day,normal).keys.length,all.length);
  assert.equal(all.length,2600);
});

test("maximal feasible count agrees with exhaustive denominator checks on skewed supplies", () => {
  let seed = 299;
  const next = () => (seed = (48271 * seed) % 2147483647);
  for (let i=0;i<80;i++) {
    const groups = [{host:"reuters.com",p:10,supply:next()%35}];
    for(let j=0;j<5+next()%47;j++) groups.push({host:j+".example",p:5,supply:1+next()%14});
    const pool=groups.flatMap(s=>repeat(s.host,s.supply));
    const actual=finalDiscoverRecommendations(pool);
    const expected = Array.from({length:pool.length+1},(_,n)=>n)
      .filter(n=>groups.reduce((sum,g)=>sum+Math.min(g.supply,Math.floor(n*g.p/100)),0)>=n).at(-1);
    assert.equal(actual.length,expected);
    for (const {host,p} of groups) assert.ok(names(actual).filter(n=>n===host).length*100<=expected*p);
    assert.equal(new Set(actual.map(eligibleKey)).size,actual.length);
  }
});

test("an absent legacy slate differs from present malformed or misbound data", () => {
  assert.equal(readDiscoverRecommendationGate({daily_run_date:day}).state,"legacy");
  for (const value of [null,{}, {day,keys:[3],independent:{}},
    {day,keys:["same","same"],independent:{}}, {day:"2026-12-15",keys:[],independent:{}},
    {day,keys:[],independent:{"publisher.example":["invalid"]}}]) {
    assert.equal(readDiscoverRecommendationGate({daily_run_date:day,recommendations:value}).state,"invalid");
  }
  assert.equal(readDiscoverRecommendationGate({
    daily_run_date:day,recommendations:{day,keys:[],independent:{}},
  }).state,"published");
});

test("midnight does not issue yesterday's independent work alongside today's two", () => {
  const [a,b,c,d]=repeat("blog.example",4);
  const inventory=rows(45);
  const ordinary=new Set([...normal,...names(inventory)]);
  const yesterday=buildDiscoverRecommendations([a,b,...inventory],day,ordinary);
  const oldGate=readDiscoverRecommendationGate({daily_run_date:day,recommendations:yesterday});
  const nextDay="2026-12-17";
  const waiting=finalDiscoverRecommendations([a,b,...inventory],liveRecommendationKeys(oldGate,nextDay));
  assert.equal(waiting.length,inventory.length);
  assert.ok(!waiting.includes(a) && !waiting.includes(b));
  // A work originally published earlier can still be admitted by today's
  // real slate alongside a new one, with no state change to the old receipt.
  const today=buildDiscoverRecommendations([a,c,d,...inventory],nextDay,ordinary,yesterday);
  const gate=readDiscoverRecommendationGate({daily_run_date:nextDay,recommendations:today});
  const current=finalDiscoverRecommendations([a,b,c,d,...inventory],liveRecommendationKeys(gate,nextDay));
  assert.deepEqual(current.filter(x=>new URL(x.canonical_url).hostname==="blog.example"),[a,c]);
  assert.deepEqual(yesterday.independent["blog.example"],[a,b].map(eligibleKey));
});

test("canonical publisher grouping folds verified BBC, CNN (edition/amp), and *.reuters.com aliases consistently with operating-policy", () => {
  for (const host of ["bbc.co.uk", "www.bbc.co.uk", "news.bbc.co.uk", "feeds.bbci.co.uk", "bbc.com", "www.bbc.com"]) {
    assert.equal(canonicalDiscoverPublisherHost(host), "bbc.com", `${host} must fold to bbc.com`);
  }
  for (const host of ["edition.cnn.com", "amp.cnn.com", "www.cnn.com", "m.edition.cnn.com", "cnn.com"]) {
    assert.equal(canonicalDiscoverPublisherHost(host), "cnn.com", `${host} must fold to cnn.com`);
  }
  for (const host of ["reuters.com", "www.reuters.com", "uk.reuters.com", "ca.reuters.com", "jp.reuters.com"]) {
    assert.equal(canonicalDiscoverPublisherHost(host), "reuters.com", `${host} must fold to reuters.com`);
  }
  assert.equal(canonicalDiscoverPublisherHost("vitalik.eth.limo"), "vitalik.ca");

  // CNN aliases share a single 5% ordinary ceiling (2/40), and BBC aliases share a single 5% ceiling (2/40).
  const cnnCards = [
    card("edition.cnn.com", "a1"),
    card("amp.cnn.com", "a2"),
    card("www.cnn.com", "a3"),
    card("cnn.com", "a4"),
  ];
  const bbcCards = [
    card("www.bbc.co.uk", "b1"),
    card("news.bbc.co.uk", "b2"),
    card("www.bbc.com", "b3"),
  ];
  for (const c of cnnCards) assert.equal(discoverExposurePublisher(c)?.publisher, "cnn.com");
  for (const c of bbcCards) assert.equal(discoverExposurePublisher(c)?.publisher, "bbc.com");

  const picked = finalDiscoverRecommendations([...cnnCards, ...bbcCards, ...rows(36)]);
  assert.equal(picked.length, 40);
  assert.equal(picked.filter((c) => discoverExposurePublisher(c)?.publisher === "cnn.com").length, 2);
  assert.equal(picked.filter((c) => discoverExposurePublisher(c)?.publisher === "bbc.com").length, 2);
});