import test from "node:test";
import assert from "node:assert/strict";
import { canonicalizeUrl, parseRssOrAtomFeed } from "../discover.ts";
import { parseCanonicalFeed, parseAuthorFeed } from "../feed-parser.ts";
import { capturePublisher, observeNext, planPublisherPoll } from "../publisher-observations.ts";
import { sha256HexSync as digest } from "../markdown-content.ts";

const domain = "research-journal.example.org";
const feed = "https://" + domain + "/news.xml";
const source = { slug: "journal", name: "Journal", domain, feedUrl: feed,
  kind: "publisher", adapter: "rss", sourceCategory: "traditional_media", isActive: true, topics: ["science"],
  dailyCandidateBudget: 10, qualityWeight: 0.9, typicalReadMinutes: 7 };
const grant = { scope: {
  source_id: "76b19564-3f2f-4d95-b262-2ac82092d7c3", domain, revision: digest("journal-enrolled"),
  feed_url: feed, display_scope: "metadata_and_excerpt",
}, rssOnly: new Set() };
const env = { AI: { async run() { assert.fail("observation cannot call a provider"); } } };
const paths = n => Array.from({ length:n }, (_, i) => "story-" + String(i).padStart(4,"0"));
const url = key => "https://" + domain + "/articles/" + key;
const title = key => "The history of scientific observatories at the turn of the century " + key;
const xml = keys => "<rss version='2.0'><channel><title>Journal</title>" + keys.map(key =>
  "<item><title>" + title(key) + "</title><link>" + url(key) + "</link>" +
  "<description>A public account of how the region became a center for research and education.</description>" +
  "<pubDate>Sun, 01 Oct 2023 12:00:00 GMT</pubDate></item>").join("") + "</channel></rss>";
const response = (keys, tag = '"A"') => new Response(xml(keys), { headers: {
  etag: tag, "last-modified": "Tue, 01 Dec 2026 09:00:00 GMT", "content-type": "application/rss+xml",
} });
const positive = raw => ({
  source_id: grant.scope.source_id, revision: grant.scope.revision,
  digest: digest(raw), received: JSON.parse(raw).items.length,
});
const restart = object => JSON.parse(JSON.stringify(object));

test("same canonical work: fragment/host alias collapse without lowercasing article paths", () => {
  const names = ["CasePath", "CasePath#paragraph", "casepath", "CasePath/"];
  const links = names.map(k=>url(k).replace(k.includes("#")?domain:"---",domain.toUpperCase()));
  const rss = xml(names).replace(url("CasePath#paragraph"), links[1]);
  const atom = '<feed xmlns="http://www.w3.org/2005/Atom"><title>Journal</title>' +
    links.map((l,i)=>'<entry><title>Entry '+i+'</title><link href="'+l+'"/></entry>').join("") + "</feed>";
  const json = JSON.stringify({version:"https://jsonfeed.org/version/1.1", title:"Journal",
    items:links.map((l,i)=>({id:String(i),url:l,title:"Story "+i,content_text:"A story"}))});
  for(const raw of [rss, atom, json]) {
    for(const doc of [parseCanonicalFeed(raw,feed), parseAuthorFeed(raw,feed)]) {
      assert.deepEqual(doc.entries.map(e=>e.url), [links[0], links[2]]);
    }
  }
  assert.notEqual(canonicalizeUrl(links[0]), canonicalizeUrl(links[2]));
  assert.equal(canonicalizeUrl(links[0]), canonicalizeUrl(links[1]));
  assert.equal(parseCanonicalFeed(xml(["CasePath?edition=A","CasePath?edition=a"]),feed).entries.length,2);
});

test("legacy validator is not an intake receipt; durable complete receipt and exact source are both required",async()=>{
  const old = {etag:'"A"',lastModified:"Tue, 01 Dec 2026 09:00:00 GMT", platformChecked:true};
  for(const legacy of [old, {etag:old.etag}, {lastModified:old.lastModified}, {headers:old}]) {
    const plan=planPublisherPoll(env,source,grant,undefined,legacy);
    assert.equal(plan.kind,"poll");
    assert.equal([...plan.headers].length,0);
    await assert.rejects(capturePublisher(env,source,grant,new Response(null,{status:304}),feed,legacy));
  }
  const edition=await capturePublisher(env,source,grant,response(paths(51)),feed,old);
  assert.equal(edition.kind,"stage");
  assert.equal(edition.sample.length,10);
  assert.deepEqual(edition.sample,parseRssOrAtomFeed(xml(paths(51)),source,edition.sample[0].discovered_at));
  assert.deepEqual(edition.chunks.map(raw=>JSON.parse(raw).items.length),[25,25,1]);
  const deposited=new Set();
  let pending=restart(edition.pending), receipt;
  for(let i=0;i<edition.chunks.length;i++){
    const selected=planPublisherPoll(env,source,grant,pending,old);
    assert.equal(selected.kind,"resume");assert.equal(selected.pending.page,i);
    const submit = async raw => {
      for(const r of JSON.parse(raw).items)deposited.add(r.canonical_url);
      return positive(raw);
    };
    if(i===1) {
      // The second write succeeded, then its ACK was lost: the same page
      // must be retried without fetching or assessing the representation again.
      await assert.rejects(observeNext(env,source,grant,pending,edition.chunks[i],async raw=>{
        await submit(raw);throw Error("lost ACK");
      }));
      assert.equal(deposited.size,50);
      pending=restart(pending);
      assert.equal(pending.page,1);
      for(const delta of [{received:24},{digest:digest("wrong")},{revision:digest("stale")}]) {
        await assert.rejects(observeNext(env,source,grant,pending,edition.chunks[i],async raw=>({...positive(raw),...delta})));
      }
    }
    const result=await observeNext(env,source,grant,pending,edition.chunks[i],submit);
    if(i<2){assert.equal(result.kind,"advance"); pending=restart(result.pending);}
    else {assert.equal(result.kind,"complete");receipt=restart(result.receipt);}
  }
  assert.equal(deposited.size,51);
  assert.deepEqual([...deposited].sort(),paths(51).map(url));
  const confirmed=planPublisherPoll(env,source,grant,undefined,receipt);
  assert.equal(confirmed.headers.get("if-none-match"),old.etag);
  assert.equal(confirmed.headers.get("if-modified-since"),old.lastModified);
  const same=await capturePublisher(env,source,grant,new Response(null,{status:304}),feed,receipt);
  assert.equal(same.kind,"unchanged");
  await assert.rejects(capturePublisher(env,source,grant,new Response(null,{status:304,headers:{etag:'"B"'}}),feed,receipt));
  const other={...grant,scope:{...grant.scope,revision:digest("second")}};
  assert.equal([...planPublisherPoll(env,source,other,undefined,receipt).headers].length,0);
  assert.throws(()=>planPublisherPoll(env,source,other,pending));
  for(const corrupt of [
    {...receipt,received:10}, {...receipt,manifest:{...receipt.manifest,complete:false}},
    {...receipt,manifest:{...receipt.manifest,headers:{etag:'"B"'}}},
  ])assert.equal([...planPublisherPoll(env,source,grant,undefined,corrupt).headers].length,0);
  const reordered=await capturePublisher(env,source,grant,response(paths(51).reverse(),'"B"'),feed,receipt);
  assert.equal(reordered.kind,"stage");
  assert.notEqual(reordered.pending.edition,receipt.edition);
  assert.deepEqual(reordered.chunks,edition.chunks);
  assert.equal(reordered.pending.page,0);
  const changed=await capturePublisher(env,source,grant,response([...paths(51),"added"].reverse(),'"C"'),feed,receipt);
  assert.equal(changed.pending.manifest.count,52);
  await assert.rejects(observeNext(env,source,grant,edition.pending,changed.chunks[0],async raw=>positive(raw)));
});

test("upper source and byte budgets affect sampling and continuation, never metadata admission by rank",async()=>{
  const large = await capturePublisher(env,source,grant,response(paths(1001)),feed);
  assert.equal(large.sample.length,10);
  assert.equal(large.chunks.length,41);
  assert.equal(large.pending.manifest.count,1001);
  const unpublished=xml(["recent","future"]).replace("Sun, 01 Oct 2023 12:00:00 GMT","Wed, 01 Jan 2098 12:00:00 GMT");
  const partial=await capturePublisher(env,source,grant,new Response(unpublished),feed);
  assert.equal((await observeNext(env,source,grant,partial.pending,partial.chunks[0],async x=>positive(x))).kind,"partial");
  const grown = xml(["prefix","tail"]).replace(title("tail"), "y".repeat(4*1024*1024));
  const clipped=await capturePublisher(env,source,grant,new Response(grown),feed);
  assert.equal(clipped.pending.manifest.count,1);
  assert.equal((await observeNext(env,source,grant,clipped.pending,clipped.chunks[0],async x=>positive(x))).kind,"partial");
});

test("publisher metadata only; no new origin, external calls, bodies, private channel or forged byline",async()=>{
  const input=xml(["article","second","earlier"]).replace(url("second"),"https://other.example.org/story")
    .replace(url("earlier"),"https://"+domain+"/private/draft").replace("<item>","<item><content:encoded>NEVER_RETAIN_BODY</content:encoded>");
  const tighter = {...grant,scope:{...grant.scope,display_scope:"metadata_only"}};
  const item=await capturePublisher(env,source,tighter,new Response(input),feed);
  assert.equal(item.pending.manifest.count,1);
  assert.ok(!item.chunks[0].includes("NEVER_RETAIN_BODY"));
  const [r]=JSON.parse(item.chunks[0]).items;
  assert.equal(r.summary,"");assert.equal(r.author_name,"");
  for(const bad of [{isActive:false},{kind:"curator"},{isLinkAggregator:true},{sourceCategory:"substack"}]){
    await assert.rejects(capturePublisher(env,{...source,...bad},grant,response(["ok"]),feed));
  }
  await assert.rejects(capturePublisher(env,source,{...grant,rssOnly:new Set([domain])},response(["ok"]),feed));
  await assert.rejects(capturePublisher(env,source,grant,response(["ok"]),feed+"?private"));
  assert.equal((await capturePublisher(env,source,grant,new Response(input.replace("<item>","<generator>Substack</generator><item>")),feed)).kind,"feed_only");
});

import { draftPublisherIntake } from "../publisher-capture.ts";

// Only a deterministic storage model: no R2, provider, route, scheduler or
// claim about the latency or the eventual grant of a real deployment.
function rig() {
  const row = new Map();
  let count = 0;
  const reads = [];
  const writes = [];
  const store = {
    sourceID:grant.scope.source_id,
    async read(key, offset, length) {
      reads.push([key,offset,length]);
      const object = row.get(key);
      if(!object) return null;
      return {etag:object.etag,size:object.data.length,data:object.data.slice(offset,offset+length)};
    },
    async compareAndPut(key, tag, bytes) {
      writes.push(key);
      if (this.fault === key+":429") { this.fault = ""; throw new Error("429 slow down"); }
      if ((row.get(key)?.etag ?? null) !== tag) return false;
      row.set(key,{etag:"v"+(++count),data:bytes.slice()});
      if (this.fault === key+":ack") { this.fault = ""; throw new Error("ack lost"); }
      if (this.fault === key+":revoke") { this.fault = ""; this.grant = null; }
      return true;
    },
    grant,
  };
  const boot = () => draftPublisherIntake(env,source,store,async()=>store.grant);
  const plan = (d="2026-12-14") => boot().poll(source,d);
  const consume = async (ack=positive) => {
    const before = [reads.length,writes.length];
    const result=await boot().advance(ack);
    assert.ok(reads.length - before[0] <= 4);
    assert.ok(writes.length - before[1] <= 1);
    return result;
  };
  return {store,plan,consume,row,reads,writes,boot};
}

test("an immutable observation survives interruption; compare-and-set receipts precede conditional polling", async()=>{
  const {store,plan,consume,row,writes,reads} = rig();
  const n = 51;
  const prepared = await plan();
  const stale = await plan();
  const keys = paths(n);
  assert.deepEqual([...prepared.headers],[]);
  const input = () => new Response(xml(keys).replaceAll("scientific","世界🌏").replaceAll("A public","ℝ é 文字"),
    {headers:{etag:'"A"'}});
  const outcome = await prepared.accept(input(),feed);
  assert.equal(outcome.kind,"staged");
  assert.equal(outcome.items.length,10);
  await assert.rejects(stale.accept(response(keys.slice().reverse(),'"B"'),feed),/conflict/);
  assert.deepEqual(writes,["capture"]);
  assert.equal((await plan()).kind,"resume");
  const seen = new Set(), batches = [];
  const collect = raw => {
    const items=JSON.parse(raw).items;
    batches.push(items.length);
    for(const r of items) { seen.add(r.canonical_url); assert.match(r.title,/世界🌏/); }
    return positive(raw);
  };
  assert.equal(await consume(collect),"advance");
  assert.equal((await plan()).kind,"resume");
  await assert.rejects(consume(raw=>({...collect(raw),received:0})),/invalid/);
  store.fault="position:429";
  await assert.rejects(consume(collect),/429/);
  assert.equal((await plan()).kind,"resume");
  store.fault="position:ack";
  await assert.rejects(consume(collect),/ack lost/);
  assert.equal((await plan()).kind,"resume");
  assert.equal(await consume(collect),"complete");
  assert.deepEqual(batches,[25,25,25,25,1]);
  assert.equal(seen.size,n);
  const complete=await plan();
  assert.equal(complete.headers.get("if-none-match"),'"A"');
  assert.equal((await complete.accept(new Response(null,{status:304}),feed)).kind,"unchanged");
  const sameDay=await complete.accept(response([...keys].reverse(),'"B"'),feed);
  assert.equal(sameDay.kind,"unchanged"); // all metadata, no second assessment
  for(const kind of ["advance","advance","complete"]) assert.equal(await consume(),kind);
  assert.equal((await plan()).headers.get("if-none-match"),'"B"');
  assert.equal((await (await plan("2026-12-13")).accept(response(keys.slice(0,1),'"C"'),feed)).kind,
    "unchanged"); // old day retry cannot re-open sampling
  assert.equal(await consume(),"complete");
  store.fault="capture:ack";
  await assert.rejects((await plan("2026-12-15")).accept(response(keys.slice(0,1),'"D"'),feed),/ack lost/);
  assert.equal((await plan("2026-12-15")).kind,"resume");
  assert.equal(await consume(),"complete");
  assert.equal((await (await plan("2026-12-15")).accept(response(keys.slice(0,1),'"E"'),feed)).kind,"unchanged");
  assert.equal(await consume(),"complete");
  assert.equal(row.size,2);
  assert.ok(reads.every(([,start,n])=>start>=0 && n>0));
});

test("stage and checkpoint fence concurrent workers, missing proof, changed enrollment and revoked mutations", async()=>{
  const {store,plan,consume,row,writes,boot}=rig();
  const pair=await Promise.all([plan(),plan()]);
  const results=await Promise.allSettled(pair.map(p=>p.accept(response(paths(26)),feed)));
  assert.equal(results.filter(r=>r.status==="fulfilled" && r.value.kind==="staged").length,1);
  assert.equal(results.filter(r=>r.status==="rejected").length,1);
  const old=store.grant;
  for (const g of [null,{...old,scope:{...old.scope,revision:digest("rotation")}},
      {...old,scope:{...old.scope,source_id:"b42d48be-ed57-486b-ae7a-f40618ca2d74"}},
      {...old,rssOnly:new Set([domain])}]) {
    store.grant=g;
    await assert.rejects(consume(()=>assert.fail("no unverified ingest")));
    await assert.rejects(plan());
  }
  store.grant=old;
  await assert.rejects(boot().poll({...source,feedUrl:feed+"/fork"},"2026-12-14"),/unverified/);
  const before=writes.length;
  await assert.rejects(consume(raw=>{store.grant=null;return positive(raw);}),/unverified/);
  assert.equal(writes.length,before);
  store.grant=old;
  const contenders=await Promise.allSettled([boot().advance(positive),boot().advance(positive)]);
  assert.equal(contenders.filter(r=>r.status==="fulfilled").length,1);
  assert.equal(contenders.filter(r=>r.status==="rejected").length,1);
  assert.equal((await plan()).kind,"resume");
  const last=row.get("capture").data;
  last[last.length-1]^=1;
  await assert.rejects(consume(()=>assert.fail("reject corrupted page before ingest")));
  last[last.length-1]^=1;
  assert.equal(await consume(),"complete");
  assert.equal(await consume(),"idle");
  const pos=row.get("position").data;
  pos[pos.length-1]^=1;
  await assert.rejects(plan(),/unverified/);
  pos[pos.length-1]^=1;
  store.grant={...old,scope:{...old.scope,revision:digest("rotation")}};
  assert.deepEqual([...(await plan()).headers],[]);
  assert.equal((await (await plan()).accept(response(paths(1)),feed)).kind,"unchanged");
  assert.equal(await consume(raw=>({...positive(raw),revision:store.grant.scope.revision})),"complete");
});

test("no sample on post-commit withdrawal; no validator from a partial feed or an interrupted capture",async()=>{
  const {store,plan,consume}=rig();
  store.fault="capture:429";
  await assert.rejects((await plan()).accept(response(paths(1)),feed),/429/);
  assert.deepEqual([...(await plan()).headers],[]);
  store.fault="capture:revoke";
  await assert.rejects((await plan()).accept(response(paths(1)),feed),/unverified/);
  await assert.rejects(consume(()=>assert.fail("revoked")));
  store.grant=grant;
  assert.equal((await plan()).kind,"resume");
  assert.equal(await consume(),"complete");
  const provisional=await plan();
  store.grant=null;
  await assert.rejects(provisional.accept(new Response(null,{status:304}),feed));
  store.grant=grant;
  const dated=xml(paths(2)).replace("01 Oct 2023","01 Oct 2090");
  assert.equal((await (await plan()).accept(new Response(dated,{headers:{etag:'"partial"'}}),feed)).kind,"unchanged");
  assert.equal(await consume(),"partial");
  assert.deepEqual([...(await plan()).headers],[]);
  await assert.rejects((await plan()).accept(new Response(null,{status:304}),feed));
});

test("long headers use bounded ranges, no fixed number of pages and one page per resumed dispatch",async()=>{
  const {plan,consume,reads,row} = rig();
  const n=1511;
  assert.equal((await (await plan()).accept(response(paths(n)),feed)).items.length,10);
  const committed=new Set();
  let count=0;
  while(true){
    const kind=await consume(raw=>{
      const items=JSON.parse(raw).items;
      assert.ok(items.length<=25);
      for(const item of items) committed.add(item.canonical_url);
      return positive(raw);
    });
    count++;
    if(kind==="complete")break;
    assert.ok(count<=Math.ceil(n/25));
  }
  assert.equal(committed.size,n);
  assert.equal(count,61);
  assert.equal(row.size,2);
  const captureSize=row.get("capture").data.length;
  assert.ok(reads.every(([key,,length])=>key!=="capture"||length<captureSize));
  assert.equal((await plan()).headers.get("if-none-match"),'"A"');
});

test("a publisher validator can advance only after every chunk has a durable receipt", async () => {
  for (const count of [1, 24, 25, 26, 49, 50, 51, 77]) {
    const keys = paths(count);
    const etag = '"edition-' + count + '"';
    const staged = await capturePublisher(env, source, grant, response(keys, etag), feed);
    assert.equal(staged.kind, "stage");
    assert.equal(staged.chunks.length, Math.ceil(count / 25));
    for (const lost of staged.chunks.keys()) {
      let pending = restart(staged.pending);
      const committed = new Set();
      const accept = async raw => {
        for (const item of JSON.parse(raw).items) committed.add(item.canonical_url);
        return positive(raw);
      };
      for (const [index, chunk] of staged.chunks.entries()) {
        const plan = planPublisherPoll(env, source, grant, pending);
        assert.equal(plan.kind, "resume");
        assert.equal(plan.pending.page, index);
        if (lost === index) {
          await assert.rejects(observeNext(env, source, grant, pending, chunk, async raw => {
            await accept(raw);
            throw new Error("lost reply");
          }), /lost reply/);
          pending = restart(pending);
          assert.equal(pending.page, index);
        }
        const next = await observeNext(env, source, grant, pending, chunk, accept);
        if (index + 1 < staged.chunks.length) {
          assert.equal(next.kind, "advance");
          pending = restart(next.pending);
        } else {
          assert.equal(next.kind, "complete");
          assert.deepEqual([...committed].sort(), keys.map(url));
          const poll = planPublisherPoll(env, source, grant, undefined, restart(next.receipt));
          assert.equal(poll.headers.get("if-none-match"), etag);
          const result = await capturePublisher(env, source, grant, new Response(null, { status: 304 }), feed, next.receipt);
          assert.equal(result.kind, "unchanged");
        }
      }
    }
  }
});
