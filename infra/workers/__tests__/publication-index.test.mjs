import assert from "node:assert/strict";
import { test } from "node:test";
import { PUBLICATION_INDEXES, readPublicationLinks } from "../publication-index.ts";
import { buildDiscoverSourceAccessRegistry } from "../discover-source-registry.ts";
import { CURATED_DISCOVER_SOURCES, mergeDiscoverSourceDirectories, refreshDiscoverCatalog } from "../discover.ts";

const reuters = PUBLICATION_INDEXES.find(s => s.domain === "reuters.com");
const caixin = PUBLICATION_INDEXES.find(s => s.domain === "caixinglobal.com");
const title = "How international trade changed the global economy";
const now = new Date().toISOString();
function card(uri, handle = "reuters.com", createdAt = now) {
  return { post: { author: { handle }, record: { createdAt }, embed: { external: { uri, title } } } };
}

test("index sources keep fixed routing when mirrored by PostgreSQL and respect withdrawal", () => {
  assert.equal(PUBLICATION_INDEXES.length, 11);
  for (const source of PUBLICATION_INDEXES) {
    assert.notEqual(CURATED_DISCOVER_SOURCES.find(s => s.slug === source.slug).isActive, false);
    const [merged] = mergeDiscoverSourceDirectories([source], [{
      feed_url: source.feedUrl, domain: "incorrect.example", adapter: "rss", is_withdrawn: true,
    }]);
    assert.equal(merged.adapter, "publication_index");
    assert.equal(merged.domain, source.domain);
    assert.equal(merged.isActive, false);
  }
});

test("one allowlisted HEAD resolves a real publisher URL without requesting the article or fabricating metadata", async t => {
  const calls = [], jobs = [];
  t.mock.method(globalThis, "fetch", async (url, init) => {
    calls.push([url, init.method, init.redirect]);
    if (url === reuters.feedUrl) return Response.json({ feed: [
      card("https://reut.rs/ignore", "outsider.example"),
      card("https://reut.rs/old", "reuters.com", "2001-01-01"),
      card("https://reut.rs:8080/invalid"), card("https://reuters.com.example/a/invalid-page"),
      card("https://reut.rs/wrong"), card("https://reut.rs/correct"),
      card("https://www.reuters.com/world/article-example?taid=2"),
    ] });
    return new Response(null, { status: 301, headers: { location: url.endsWith("wrong")
      ? "https://bit.ly/another" : "https://www.reuters.com/world/article-example?link_source=ta_bluesky_link&taid=1" } });
  });
  const {links} = await readPublicationLinks(reuters, now, 10, "test");
  assert.deepEqual(links.map(link => link.url), ["https://www.reuters.com/world/article-example"]);
  assert.deepEqual(calls, [[reuters.feedUrl, undefined, "error"],
    ["https://reut.rs/wrong", "HEAD", "manual"], ["https://reut.rs/correct", "HEAD", "manual"]]);
  const result = await refreshDiscoverCatalog({}, undefined, [reuters]);
  assert.equal(result.items.length, 1);
  assert.equal(result.items[0].canonical_url,links[0].url);
  assert.equal(result.items[0].rights_state,"metadata_only");
  assert.equal(result.synced_sources, 1);
});

test("Bing wrapper is parsed as data and only recent HTTPS publisher links survive", async t => {
  const urls = ["https://www.caixinglobal.com/2026/market-brief.html", "https://other.example/2026/another-article",
    "http://caixinglobal.com/news/old-address", "https://caixinglobal.com@evil.example/2026/foreign"];
  t.mock.method(globalThis, "fetch", async url => {
    assert.equal(url, caixin.feedUrl);
    return new Response("<rss><channel>" + urls.map(target => `<item><title>${title}</title>
      <description><![CDATA[<p>Here are the public details of this report on international trade.</p>]]></description>
      <pubDate>${new Date(now).toUTCString()}</pubDate>
      <link>http://www.bing.com/news/apiclick.aspx?url=${encodeURIComponent(target)}</link></item>`).join("") + "</channel></rss>");
  });
  const result = await readPublicationLinks(caixin, now, 10, "test");
  assert.deepEqual(result.links.map(link => link.url), [urls[0]]);
  assert.equal(result.links[0].summary, "Here are the public details of this report on international trade.");
});

test("indexed Jev metadata preserves an existing public description without requesting the destination", async t=>{
  const cnbc = PUBLICATION_INDEXES.find(s=>s.domain==="cnbc.com");
  const publicDetail = "How the new agreement affects the cost of importing a car. ";
  const feed = [publicDetail.repeat(10),title,null,"<b>"+publicDetail+"</b> https://tracking.example/?k=private"]
    .map((description,i)=>{
      const entry=card("https://www.cnbc.com/2026/12/12/report-"+i+".html","cnbc.com");
      entry.post.embed.external.description=description;
      return entry;
    });
  const calls=[];
  t.mock.method(globalThis,"fetch",async url=>{
    calls.push(url);
    return Response.json({feed});
  });
  const result=await refreshDiscoverCatalog({},undefined,[cnbc],{enrichCovers:false});
  assert.deepEqual(calls,[cnbc.feedUrl]);
  const byUrl = new Map(result.items.map(item=>[item.canonical_url,item.summary]));
  assert.equal(byUrl.size,4);
  assert.deepEqual(feed.map(e=>byUrl.get(e.post.embed.external.uri)),[publicDetail.repeat(10).slice(0,420),"","",publicDetail.trim()]);
});

test("index fallback filters off-domain HN results and rejects arbitrary feed input", async t => {
  const calls = [];
  t.mock.method(globalThis, "fetch", async url => {
    calls.push(url);
    if (!url.startsWith("https://hn.algolia.com/")) return new Response("", { status: 503 });
    return Response.json({ hits: [null, ...["www.reuters.com", "reuters.com.fake"].map(host => ({
      title, url: "https://" + host + "/economy/article-example", created_at: now,
    }))] });
  });
  const result = await readPublicationLinks(reuters, now, 2, "test");
  assert.equal(result.links.length, 1);
  assert.equal(result.provider, "hn.algolia.com");
  assert.deepEqual(result.indexEvidence, { parsed: 0, partial: 1, malformed: 0, unavailable: 2 });
  await readPublicationLinks({ ...reuters, feedUrl: "https://other.example/rss" }, now, 2, "test");
  assert.equal(calls.length, 3);
});

test("a bounded index with an advertised continuation keeps its link but reports partial without following it", async t => {
  const destination = "https://www.caixinglobal.com/2026/synthetic-market-brief.html";
  const upstream = [];
  t.mock.method(globalThis, "fetch", async value => {
    upstream.push(value);
    return new Response(`<feed xmlns="http://www.w3.org/2005/Atom"><title>Sampled headlines</title>
      <link rel="next" href="https://www.bing.com/news/search?page=2"/>
      <entry><title>${title}</title><link href="${destination}"/><published>${now}</published></entry></feed>`);
  });
  const result = await readPublicationLinks(caixin, now, 10, "test");
  assert.deepEqual(result.links.map(link => link.url), [destination]);
  assert.deepEqual(result.indexEvidence, {parsed: 0, partial: 1, malformed: 0, unavailable: 0});
  assert.deepEqual(upstream, [caixin.feedUrl]);
});

test("durable Reuters capture reads all valid entries in its existing bounded Bing response",async t=>{
  const urls=Array.from({length:52},(_,i)=>"https://reuters.com/world/fictional-wire-"+i);
  const calls=[];
  t.mock.method(globalThis,"fetch",async value=>{
    const page=new URL(String(value));
    calls.push(page.hostname);
    if(page.hostname==="public.api.bsky.app")return new Response(null,{status:503});
    assert.equal(page.hostname,"www.bing.com");
    return new Response('<rss version="2.0"><channel><title>Fictional Index</title>'+
      urls.map((url,i)=>"<item><title>Synthetic Index Article "+i+"</title><link>"+url+
         "</link><pubDate>"+new Date(now).toUTCString()+"</pubDate></item>").join("")+"</channel></rss>");
  });
  const captured=await readPublicationLinks(reuters,now,1,"test",{pending:[],resume:false});
  assert.deepEqual(captured.links.map(item=>item.url),urls);
  assert.deepEqual(calls,["public.api.bsky.app","www.bing.com"]);
  assert.equal(captured.indexEvidence.parsed,1);
  calls.length=0;
  const preview=await readPublicationLinks(reuters,now,100,"test");
  assert.equal(preview.links.length,40,"the pre-existing bounded preview is not an ingestion limit");
  assert.deepEqual(calls,["public.api.bsky.app","www.bing.com"]);
});

test("a bounded shortlink timeout never drops the rest of a fully received Reuters sample",async t=>{
  const urls=Array.from({length:14},(_,i)=>"https://reuters.com/world/fictional-direct-"+i);
  const shorts=["https://reut.rs/stagedone","https://reut.rs/stagedtwo"];
  const destinations=shorts.map((_url,i)=>"https://reuters.com/world/fictional-resolved-"+i);
  const fetches=[];
  const schedule=globalThis.setTimeout;
  let expire,first=true;
  t.mock.method(globalThis,"setTimeout",(callback,ms,...args)=>{
    if(ms===12000)expire=callback;
    return schedule(callback,ms,...args);
  });
  t.mock.method(globalThis,"fetch",async (value,init)=>{
    const url=String(value);
    fetches.push([url,init.method||"GET"]);
    if(url===reuters.feedUrl)return Response.json({feed:[card(shorts[0]),...urls.map(u=>card(u)),card(shorts[1])]});
    if(shorts.includes(url)){
      assert.equal(init.method,"HEAD");
      if(first){
        expire();
        assert.equal(init.signal.aborted,true);
        throw new DOMException("fixture read deadline","AbortError");
      }
      return new Response(null,{status:302,headers:{location:destinations[shorts.indexOf(url)]}});
    }
    return new Response(null,{status:503});
  });
  const captured=await readPublicationLinks(reuters,now,1,"test",{pending:[],resume:false});
  assert.deepEqual(captured.links.map(item=>item.url),urls);
  assert.deepEqual(new Set(captured.continuation.pending.map(item=>item.url)),new Set(shorts));
  assert.deepEqual(fetches,[[reuters.feedUrl,"GET"],[shorts[0],"HEAD"]]);
  first=false;
  const resumed=await readPublicationLinks(reuters,now,1,"test",captured.continuation);
  assert.deepEqual(new Set(resumed.links.map(item=>item.url)),new Set(destinations));
  assert.deepEqual(fetches,[[reuters.feedUrl,"GET"],[shorts[0],"HEAD"],[shorts[1],"HEAD"],[shorts[0],"HEAD"]]);
});

test("publication indexes carry neutral qualityWeight 0.90, validated audit status, alias/subdomain destinations, and gift-token stripping", async t => {
  for (const source of PUBLICATION_INDEXES) {
    assert.equal(source.qualityWeight, 0.90, source.slug);
    const [audit] = buildDiscoverSourceAccessRegistry([source]);
    assert.equal(audit.status, "active_validated_free_public", source.slug);
    assert.equal(audit.last_verified_at, "2026-12-13", source.slug);
  }
  const cnn = PUBLICATION_INDEXES.find(s => s.domain === "cnn.com");
  const urls = [
    "https://edition.cnn.com/2026/12/23/world/climate-summit-deal/index.html?utm_term=hero&smid=share&unlocked_article_code=gift123",
    "https://amp.cnn.com/2026/12/23/business/markets-report/index.html?fbclid=fb1&accessToken=tok1&ocid=msn",
    "https://cnn.com.evil.example/2026/12/23/world/fake-story/index.html",
  ];
  t.mock.method(globalThis, "fetch", async () =>
    new Response("<rss><channel>" + urls.map(target => `<item><title>${title}</title>
      <pubDate>${new Date(now).toUTCString()}</pubDate>
      <link>http://www.bing.com/news/apiclick.aspx?url=${encodeURIComponent(target)}</link></item>`).join("") + "</channel></rss>"),
  );
  const cnnRes = await readPublicationLinks(cnn, now, 10, "test");
  assert.deepEqual(cnnRes.links.map(l => l.url), [
    "https://edition.cnn.com/2026/12/23/world/climate-summit-deal/index.html",
    "https://amp.cnn.com/2026/12/23/business/markets-report/index.html",
  ]);

  t.mock.method(globalThis, "fetch", async () =>
    Response.json({
      feed: [
        card("https://uk.reuters.com/world/uk/energy-transition-2026-12-23/?taid=1&gclid=g1&at_medium=RSS&at_campaign=rss&gift_code=secret"),
        card("https://ca.reuters.com/business/finance/central-bank-2026-12-23/?pk_campaign=p1&pk_kwd=k1&view_token=vt1"),
      ],
    }),
  );
  const reutersRes = await readPublicationLinks(reuters, now, 10, "test");
  assert.deepEqual(reutersRes.links.map(l => l.url), [
    "https://uk.reuters.com/world/uk/energy-transition-2026-12-23/",
    "https://ca.reuters.com/business/finance/central-bank-2026-12-23/",
  ]);
});
