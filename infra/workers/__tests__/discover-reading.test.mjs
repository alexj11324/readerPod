import { test } from "node:test";
import assert from "node:assert/strict";
import { readPublicArticle, runReadingJob } from "../discover-reading.ts";
import { publishedReading, PUBLISHED_READING_KEY, reviewedArticle, readingKey } from "../public-reading.ts";
import { DISCOVER_CATALOG_R2_KEY } from "../discover-metadata.ts";

const url = "https://aeon.co/essays/public";
const body = Array.from({ length: 12 }, (_, i) =>
  `<p>Chapter ${i} describes the relationship between science and art. During the Renaissance many people studied how light changed with distance, time and the seasons.</p>`).join("");
function page(meta="", content=body) {
  return new Response(`<!doctype html><html><head><title>Light and art</title>${meta}</head><body><article><h1>Light and art</h1>${content}</article></body></html>`,{headers:{"content-type":"text/html"}});
}

test("automatic Discover never serves raw collection without an official edition", async () => {
  const rawOnlyEpisode = {
    content_kind: "podcast_episode",
    source_domain: "readerpod-fixture.example",
    canonical_url: "https://readerpod-fixture.example/old-episode",
  };
  const retainedOfficialArticle = {
    content_kind: "article",
    source_domain: "worksinprogress.co",
    canonical_url: "https://worksinprogress.co/issue/older-public-article/",
    published_at: "2025-01-01T00:00:00.000Z",
  };
  const gets = [];
  let publication;
  const env = {
    DISCOVER_AUTOMATIC_READING: "true",
    CONTENT_BUCKET: {
      async get(key) {
        gets.push(key);
        if (key === DISCOVER_CATALOG_R2_KEY) return { json: async () => ({ items: [rawOnlyEpisode] }) };
        if (key === PUBLISHED_READING_KEY && publication) return { json: async () => publication };
        return null;
      },
    },
  };
  assert.equal(await publishedReading(env), null);
  assert.ok(!gets.includes(DISCOVER_CATALOG_R2_KEY), "raw input must not even be read");
  publication = { automated: true, items: [retainedOfficialArticle], item_count: 1 };
  assert.deepEqual((await publishedReading(env)).items, [retainedOfficialArticle]);
  assert.ok(!gets.includes(DISCOVER_CATALOG_R2_KEY));
});

test("reviewed article paths only, no restricted publishers, previews or tokens", () => {
  for (const bad of ["https://fortune.com/article/free", "https://www.reuters.com/world/item", "https://apnews.com/article/item", url+"?token=1",url+"/preview",url.replace("aeon.co","aeon.co.evil.org")]) assert.equal(reviewedArticle(bad),false);
});

test("legacy reading skips accepted articles and rejects restricted first attempts, redirects and short text", async t => {
  let response;
  t.mock.method(globalThis,"fetch",async (target,init)=>{
    assert.equal(target,url);
    assert.equal(init.redirect,"manual");
    assert.equal(init.credentials,"omit");
    return response;
  });
  const cache = new Map();
  const env = { IMPORT_QUEUE:{}, CONTENT_BUCKET:{put:(k,v)=>cache.set(k,v),delete:k=>cache.delete(k),
    get:async k=>cache.has(k)?{key:k,json:async()=>JSON.parse(cache.get(k))}:null} };
  response = page();
  await runReadingJob(env,{kind:"discover_reading",urls:[url]});
  assert.equal(JSON.parse(cache.get(readingKey(url))).access_state,"public_full");
  response = page('<script type="application/ld+json">{"@type":"NewsArticle","isAccessibleForFree":false}</script>');
  await runReadingJob(env,{kind:"discover_reading",urls:[url]});
  assert.equal(cache.size,1);
  assert.equal(globalThis.fetch.mock.calls.length,1);
  assert.equal(await readPublicArticle(url,{}),null,"a restricted first attempt stays ineligible");
  response = new Response(null,{status:302,headers:{location:"https://example.com/"}});
  assert.equal(await readPublicArticle(url,{}),null);
  response = page("","<p>Short excerpt only</p>");
  assert.equal(await readPublicArticle(url,{}),null);
});

test("both personalized response aliases keep admitted public readings across the former TTL", async () => {
  const { readingFilter, READING_TTL } = await import("../public-reading.ts");
  const { normalizeBackendDiscoverSectionPayload, mergeBackendPersonalizedDiscoverFeed } = await import("../discover.ts");
  const old = url+"-expired";
  const env = {DISCOVER_PUBLIC_READING:"true",CONTENT_BUCKET:{list:async ({cursor})=>cursor
    ? {objects:[{key:readingKey(url),uploaded:new Date()}],truncated:false}
    : {objects:[{key:readingKey(old),uploaded:new Date(Date.now()-READING_TTL)}],cursor:"more",truncated:true}}};
  const valid = await readingFilter(env);
  const cards = [url,old,"https://fortune.com/article/paid"].map(canonical_url=>({canonical_url}));
  assert.equal(valid({canonical_url:url,url:old}),false);
  assert.equal(valid({content_kind:"podcast_episode"}),true);
  const section = normalizeBackendDiscoverSectionPayload({items:cards},valid);
  assert.deepEqual(section.cards.map(c=>c.canonical_url),[url,old]);
  assert.deepEqual(section.items,section.cards);
  const feed = mergeBackendPersonalizedDiscoverFeed({sections:[{section_key:"for_you",cards:[]}]},
    {sections:[{section_key:"for_you",cards}]},valid);
  assert.deepEqual(feed.sections[0].cards.map(c=>c.canonical_url),[url,old]);
  env.CONTENT_BUCKET.list = async () => { throw Error("offline"); };
  assert.equal((await readingFilter(env))(cards[0]),false);
});

test("Discover opens the verified body and rejects missing proof without fetching", async t => {
  const { handleWebExtract } = await import("../extract.ts");
  t.mock.method(globalThis,"fetch",async()=>assert.fail("no network fallback"));
  const env={DISCOVER_PUBLIC_READING:"true",CONTENT_BUCKET:{get:async key=>key===readingKey(url)
    ? {uploaded:new Date(),json:async()=>({canonical_url:url,access_state:"public_full",blocks:[{plain_text:"public article"}]})}:null}};
  const open = target => handleWebExtract(new Request("https://api.example/v1/extract",{
    method:"POST",body:JSON.stringify({url:target,context:"discover"})}),env);
  assert.equal((await open(url)).headers.get("X-Discover-Reading"),"verified");
  assert.equal((await open(url+"-unknown")).status,404);
});

test("diagnostics cannot publish or send credentials and distinguish access failures", async t => {
  let calls=0;
  t.mock.method(globalThis,"fetch",async()=>{
    calls++;
    return calls===1 ? new Response(null,{status:403}) : page('<script type="application/ld+json">{"isAccessibleForFree":false}</script>');
  });
  const results=[];
  const env={IMPORT_QUEUE:{},CONTENT_BUCKET:{get:async()=>null,put:(key,data)=>results.push([key,JSON.parse(data)])}};
  for (const target of ["https://www.nytimes.com/2026/test","https://www.newyorker.com/story/article","https://www.reuters.com/world/article","https://www.nytimes.com/2026/test?key=1"]) {
    await runReadingJob(env,{kind:"discover_reading",audit:true,urls:[target]});
  }
  assert.equal(calls,2);
  assert.deepEqual(results.map(([key])=>key.split("/")[3]),["http_403","declared_paid","unreviewed_path","unreviewed_path"]);
  assert.ok(results.every(([key,data])=>key.startsWith("discover/reading-audit/") && !data.blocks && !data.markdown_body));
});

test("illustrated public reading verifies retained captions without inflating the prose count", async t => {
  const { extractArticleFromHtml } = await import("../extract.ts");
  const { normalizeImageLookupKey } = await import("../markdown-content.ts");
  const photo = (id, width) => `https://aeon.co/.netlify/images?url=%2Fphotos%2F${id}.jpg&w=${width}`;
  const figure = (id, caption, width = 900, alt = "Alt only") =>
    `<figure><img src="${photo(id,width)}" alt="${alt}">${caption ? `<figcaption>${caption}</figcaption>` : ""}</figure>`;
  const one = "At the northern observatory the team recorded how the color of the sky changed between dawn and noon.";
  const two = "The southern observatory measured the position of the sun in winter and in summer using a large mirror.";
  const figures = figure(1, one) + figure(1, one, 480) + figure(2, two);
  const baseline = await extractArticleFromHtml(await page().text(), url, true);
  const words = baseline.quality_signals.word_count;
  const claim = Math.ceil((words + 28) / 0.85);
  const check = async (images, count = claim, meta = "") => extractArticleFromHtml(
    await page(`<script type="application/ld+json">{"@type":"Article","wordCount":${count}}</script>${meta}`, body + images).text(), url, true);
  assert.equal(normalizeImageLookupKey(photo(1, 900)), normalizeImageLookupKey(photo(1, 480)));
  assert.notEqual(normalizeImageLookupKey(photo(1, 900)), normalizeImageLookupKey(photo(2, 900)));
  const article = await check(figures);
  assert.equal(article.quality_signals.word_count, words);
  assert.deepEqual(article.blocks.filter(b => b.block_type === "image").map(b => b.plain_text), [one, two]);
  await assert.rejects(check(figure(1, one) + figure(2, one)), /incomplete_article/);
  await assert.rejects(check(figure(1, "", 900, one) + figure(2, "", 900, two)), /incomplete_article/);
  await assert.rejects(check(figure(1, baseline.blocks[0].plain_text) + figure(2, two)), /incomplete_article/);
  await assert.rejects(check(figures, claim + 100), /incomplete_article/);
  await assert.rejects(check(figures, claim, '<meta name="article:access" content="paid">'), /restricted_article/);
  t.mock.method(globalThis, "fetch", async () => page("", body.split("</p>").slice(0, 7).join("</p>") + "</p>" + figures));
  assert.equal(await readPublicArticle(url, {}), null);
});

test("publisher alias validation refuses navigation, downgrades and second host changes",async t=>{
  const {inspectRecoveryOrigin}=await import("../discover-reading.ts");
  const host="journal.example.org",address="https://"+host+"/news/science",alias=address.replace("://","://www.");
  let move,seen;
  t.mock.method(globalThis,"fetch",async (target,init)=>{
    seen.push(target);
    assert.equal(init.credentials,"omit");
    assert.equal(init.redirect,"manual");
    return move(target);
  });
  const jump=(location,status=301)=>new Response(null,{status,headers:{location}});
  for(const [target,status=301] of [
    [alias,302],[alias,307],[alias+"?auth=a"],[alias+"#section"],[alias+"/extra"],
    [alias.replace("https:", "http:")],[alias.replace("www.","a.")],[alias.replace("www.","user@www.")],
    [alias.replace(".org/",".org:8443/")],[alias.replace(".org/",".org.example.net/")],
    [alias.replace("/news","/login")],[alias.replace("/news","/public/../news")],
    [alias.replace("/news","/%2E/news")],["https://127.0.0.1/news/science"],["https://["],
  ]){
    seen=[];move=()=>jump(target,status);
    const outcome=await inspectRecoveryOrigin(address,{}, {sourceDomain:host,stage:"free"});
    assert.equal(outcome.reason,"stop",target);
    assert.deepEqual(seen,[address],target);
  }
  seen=[];move=url=>jump(url===address?alias:address);
  assert.equal((await inspectRecoveryOrigin(address,{}, {sourceDomain:host,stage:"free"})).reason,"stop");
  assert.deepEqual(seen,[address,alias]);
  for (const stage of ["recovery","confirm"]) {
    seen=[];move=()=>jump(alias);
    assert.equal((await inspectRecoveryOrigin(address,{}, {sourceDomain:host,stage})).reason,"stop");
    assert.deepEqual(seen,[address]);
  }
  // A reviewed third-party path cannot authorize a www alias either.
  seen=[];move=()=>jump("https://www.aeon.co/essays/public");
  assert.equal((await inspectRecoveryOrigin(url,{}, {stage:"free"})).reason,"stop");
  assert.deepEqual(seen,[url]);
});

test("article transport accepts an exact www alias only when its own public document is verified",async t=>{
  const {inspectRecoveryOrigin}=await import("../discover-reading.ts");
  const host="science.example.org",address="https://www."+host+"/news/astronomy",alias="https://"+host+"/news/astronomy";
  let document;
  t.mock.method(globalThis,"fetch",async (target)=>{
    if(target===address)return new Response(null,{status:308,headers:{location:alias}});
    assert.equal(target,alias);
    return document;
  });
  const check=()=>inspectRecoveryOrigin(address,{}, {sourceDomain:host,stage:"free"});
  document=page('<link rel="canonical" href="'+alias+'">');
  const result=await check();
  assert.equal(result.reason,"public_full");
  assert.equal(result.article.canonical_url,address);
  for (const metadata of [
    '<link rel="canonical" href="https://external.example.org/other">',
    '<script type="application/ld+json">{"@type":"Article","isAccessibleForFree":false}</script>',
    '<meta property="article:access" content="subscriber">',
  ]) {
    document=page(metadata);
    assert.equal((await check()).reason,"stop");
  }
  document=page("",'<form><input type="password"></form>'+body);
  assert.equal((await check()).reason,"stop");
});
