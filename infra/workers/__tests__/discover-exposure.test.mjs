import {test} from "node:test";
import assert from "node:assert/strict";
import {createHmac} from "node:crypto";
import {discoverPublisher,finalDiscoverExposurePort,limitFinalDiscoverSections,widenRecommendationOffers} from "../discover-exposure.ts";
import {readingDigest} from "../public-reading.ts";

const card = (domain,i,source=domain) => ({canonical_url:"https://"+domain+"/story/"+i,source_domain:source,content_kind:"article"});
const selection = Array.from({length:21},(_,i)=>card("paper-"+i+".example.org",i));
const policy="recommendation-exposure-v1";
const headers={"Cache-Control":"private, no-store"};
const secret="synthetic-only-verified-worker";

test("canonical publisher proof combines WWW and does not use a redirect collector or brand label",()=>{
  assert.equal(discoverPublisher(card("www.journal.example.org",1)).key,
    discoverPublisher(card("journal.example.org",2,"journal.example.org")).key);
  assert.equal(discoverPublisher(card("unrelated.example.org",3,"reuters.com")).domain,"");
  assert.equal(discoverPublisher(card("reuters.com",4)).domain,"reuters.com");
  assert.equal(discoverPublisher({...card("podcasts.apple.com",5),content_kind:"podcast_episode"}).domain,"");
});

test("one already-renderable final window, not another fetch or rank; exact authenticated operation",async()=>{
  let calls=0;
  const port=finalDiscoverExposurePort(secret,"owner-fixture",async (raw,proof)=>{
    calls++;
    assert.equal(proof,createHmac("sha256",secret)
      .update("readerpod:recommendation-exposure-v1\n"+readingDigest(raw)).digest("hex"));
    const data=JSON.parse(raw);
    assert.equal(data.protocol,policy);
    assert.equal(data.subject,"owner-fixture");
    assert.equal(data.cards.length,21);
    assert.equal(data.cards[0].publisher,"paper-0.example.org");
    assert(!raw.includes("/story/"),"no URLs are forwarded");
    const selected=Array.from({length:20},(_,i)=>i+1);
    const tail=selected.slice(-19).map(i=>discoverPublisher(selection[i]).key);
    return Response.json({protocol:policy,window:readingDigest(raw),selected,tail},{headers});
  });
  const output=await limitFinalDiscoverSections([{key:"top",cards:selection.slice(0,6)},
    {key:"others",cards:selection.slice(6)}],[],port);
  assert.equal(calls,1);
  assert.equal(output.state,"current");
  assert.deepEqual(output.sections.flatMap(s=>s.cards),selection.slice(1));
});

test("missing/mixed/out-of-window or partial receipt cannot present stale or rounded recommendations",async()=>{
  for(const kind of ["unknown","legacy","partial","reordered","mismatched_tail","wrong_window","cached"]){
    const port=finalDiscoverExposurePort(secret,"owner-fixture",async raw=>{
      const selected=Array.from({length:20},(_,i)=>i);
      const tail=selected.slice(-19).map(i=>discoverPublisher(selection[i]).key);
      if(kind==="unknown")return null;
      return Response.json({
        protocol:kind==="legacy"?"old":policy,window:kind==="wrong_window"?"wrong":readingDigest(raw),
        selected:kind==="partial"?selected.slice(0,19):kind==="reordered"?[...selected].reverse():selected,
        tail:kind==="mismatched_tail"?tail.slice(1):tail,
      },{headers:kind==="cached"?{"Cache-Control":"public, max-age=10"}:headers});
    });
    assert.deepEqual(await limitFinalDiscoverSections([{cards:selection}],[],port),{state:"unavailable"},kind);
  }
  const port=finalDiscoverExposurePort(secret,"owner-fixture",async()=>{throw Error("no calls with <20 renderable")});
  assert.deepEqual(await limitFinalDiscoverSections([{cards:selection.slice(0,19)}],[],port),
    {state:"insufficient_diversity"});
});

test("a missing signed reader performs no quota resolution or writes",async()=>{
  const missing=finalDiscoverExposurePort(secret,"",async()=>{throw Error("not a guest path")});
  assert.equal(await missing(selection,[]),null);
});

test("a dominant 96+ prefix still offers ranked alternatives, without hiding original rows",()=>{
  const dense=Array.from({length:130},(_,i)=>card(i%2?"www.journal.example.org":"journal.example.org",i));
  const late=Array.from({length:31},(_,i)=>card("paper-"+i+".example.org",i));
  const ranked=[...dense,...late];
  const offered=widenRecommendationOffers(ranked,96,x=>x);
  assert.equal(new Set(offered.slice(0,96).map(x=>discoverPublisher(x).key)).size,32);
  assert.equal(offered[0],dense[0]);
  assert.deepEqual(offered.filter(x=>late.includes(x)),late);
  assert.deepEqual(offered.filter(x=>dense.includes(x)),dense);
  assert.equal(new Set(offered).size,ranked.length);
  assert.equal(widenRecommendationOffers(dense,96,x=>x),dense,"true scarcity is not hidden");
  const balanced=[...late,...dense.slice(0,80)];
  assert.equal(widenRecommendationOffers(balanced,96,x=>x),balanced,"normal ordered frontiers are unchanged");
});

test("first viewport of eight does not determine the denominator; no rounded actual eight",async()=>{
  let calls=0;
  const port=finalDiscoverExposurePort(secret,"owner-fixture",async (raw)=>{
    calls++;
    const data=JSON.parse(raw);
    assert.equal(data.cards.length,20);
    const selected=Array.from({length:20},(_,i)=>i);
    const tail=selection.slice(1,20).map(item=>discoverPublisher(item).key);
    return Response.json({protocol:policy,window:readingDigest(raw),selected,tail},{headers});
  });
  const page=await limitFinalDiscoverSections([{cards:selection.slice(0,8)},{cards:selection.slice(8,20)}],[],port);
  assert.equal(page.state,"current");
  assert.equal(page.sections[0].cards.length,8);
  assert.equal(page.sections.flatMap(s=>s.cards).length,20);
  assert.deepEqual(await limitFinalDiscoverSections([{cards:selection.slice(0,8)}],[],port),
    {state:"insufficient_diversity"});
  assert.equal(calls,1);
});

test("terminal removal can leave 58 compliant final cards without padding or dropping a second block",async()=>{
  const input=Array.from({length:59},(_,i)=>card([0,20,40].includes(i)?"main.example.org":"paper-"+i+".example.org",i));
  const port=finalDiscoverExposurePort(secret,"owner-fixture",async raw=>{
    const selected=Array.from({length:59},(_,i)=>i).filter(i=>i!==40);
    const tail=selected.slice(-19).map(i=>discoverPublisher(input[i]).key);
    return Response.json({protocol:policy,window:readingDigest(raw),selected,tail},{headers});
  });
  const result=await limitFinalDiscoverSections([{cards:input.slice(0,23)},{cards:input.slice(23)}],[],port);
  assert.equal(result.state,"current");
  const output=result.sections.flatMap(s=>s.cards);
  assert.equal(output.length,58);
  assert.equal(output.filter(row=>row.source_domain==="main.example.org").length,2);
  assert(!output.includes(input[40]));
});
