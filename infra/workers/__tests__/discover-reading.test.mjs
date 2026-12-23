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
  for (const bad of ["https://www.ft.com/content/free", "https://www.wsj.com/world/item", "https://www.washingtonpost.com/article/item", url+"?token=1",url+"/preview",url.replace("aeon.co","aeon.co.evil.org")]) assert.equal(reviewedArticle(bad),false);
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
  const cards = [url,old,"https://www.ft.com/content/paid"].map(canonical_url=>({canonical_url}));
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
  t.mock.method(globalThis,"fetch",async (target,init)=>{
    calls++;
    assert.equal(init.credentials,"omit");
    assert.equal(init.redirect,"manual");
    return String(target).includes("nytimes.com")
      ? new Response(null,{status:403})
      : page('<script type="application/ld+json">{"isAccessibleForFree":false}</script>');
  });
  const results=[];
  const env={IMPORT_QUEUE:{},CONTENT_BUCKET:{get:async()=>null,put:(key,data)=>results.push([key,JSON.parse(data)])}};
  for (const target of ["https://www.nytimes.com/2026/test","https://www.newyorker.com/story/article","https://www.reuters.com/world/article","https://www.nytimes.com/2026/test?key=1"]) {
    await runReadingJob(env,{kind:"discover_reading",audit:true,urls:[target]});
  }
  assert.equal(calls,3);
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

test("HTML5 pages omitting closing html tag succeed while truncated HTML stays recoverable", async () => {
  const { inspectPublicHtml } = await import("../discover-reading.ts");
  const html5Page = `<!doctype html><html><head><title>Light and art</title></head><body><article><h1>Light and art</h1>${body}</article></body><!-- Redis cache -->`;
  const accepted = await inspectPublicHtml(url, html5Page, false);
  assert.equal(accepted.reason, "public_full");
  assert.equal(accepted.article?.canonical_url, url);

  const truncated = `<!doctype html><html><head><title>Light and art</title></head><body><article><h1>Light and art</h1>${body}`;
  const partial = await inspectPublicHtml(url, truncated, false);
  assert.equal(partial.reason, "incomplete_html");
  assert.equal(partial.article, undefined);
});

test("origin fetch retries 520/403 once with desktop browser UA and distinguishes bot challenges", async t => {
  const { inspectRecoveryOrigin } = await import("../discover-reading.ts");
  const nprUrl = "https://www.npr.org/2026/12/20/nx-s1-5555555/climate-story";
  const seenHeaders = [];
  t.mock.method(globalThis, "fetch", async (_target, init) => {
    seenHeaders.push(init.headers);
    assert.equal(init.credentials, "omit");
    assert.equal(init.redirect, "manual");
    if (String(init.headers["User-Agent"]).startsWith("ReaderPod/")) {
      return new Response(null, { status: 520 });
    }
    return page();
  });
  const recoveredFree = await inspectRecoveryOrigin(nprUrl, {}, { stage: "free", sourceDomain: "npr.org" });
  assert.equal(recoveredFree.reason, "public_full");
  assert.equal(seenHeaders.length, 2);
  assert.match(seenHeaders[0].Accept, /text\/html/);
  assert.match(seenHeaders[0]["User-Agent"], /^ReaderPod\/1\.0/);
  assert.match(seenHeaders[1]["User-Agent"], /^Mozilla\/5\.0/);

  // Persistent Cloudflare challenge on 403 retries once then returns recoverable bot_challenge.
  seenHeaders.length = 0;
  t.mock.method(globalThis, "fetch", async (_target, init) => {
    seenHeaders.push(init.headers);
    return new Response("<html><head><title>Just a moment...</title></head><body>Enable JavaScript and cookies to continue</body></html>", {
      status: 403,
      headers: { "content-type": "text/html" },
    });
  });
  const challenged = await inspectRecoveryOrigin("https://www.science.org/content/article/test", {}, { stage: "free", sourceDomain: "science.org" });
  assert.equal(challenged.reason, "bot_challenge");
  assert.equal(seenHeaders.length, 2);
});

test("owner paywall and blocklist block fetching, while non-owner publishers use per-article checks", async t => {
  const { inspectRecoveryOrigin } = await import("../discover-reading.ts");
  const fetched = [];
  t.mock.method(globalThis, "fetch", async (target) => {
    fetched.push(String(target));
    return page();
  });
  for (const [blockedUrl, domain] of [
    ["https://www.ft.com/content/abc123", "ft.com"],
    ["https://www.wsj.com/world/story-123", "wsj.com"],
    ["https://www.washingtonpost.com/world/2026/12/20/story", "washingtonpost.com"],
  ]) {
    const out = await inspectRecoveryOrigin(blockedUrl, {}, { stage: "free", sourceDomain: domain });
    assert.deepEqual(out, { reason: "stop", detail: "policy" });
  }
  const envBlocked = await inspectRecoveryOrigin(url, { EXTRACTION_DOMAIN_BLOCKLIST: "aeon.co" }, { stage: "free", sourceDomain: "aeon.co" });
  assert.deepEqual(envBlocked, { reason: "stop", detail: "policy" });
  assert.deepEqual(fetched, []);

  // Non-owner-held publisher (previously in legacy KNOWN_PAYWALLED_DOMAINS) succeeds when public HTML is free.
  const openNyt = await inspectRecoveryOrigin("https://www.nytimes.com/2026/12/20/science/open-story.html", {}, {
    stage: "free",
    sourceDomain: "nytimes.com",
  });
  assert.equal(openNyt.reason, "public_full");
  assert.equal(fetched.length, 1);
});

test("primary JSON-LD paid checks ignore hasPart emailwall popups, and accept same-publisher or verified host-alias canonicals", async () => {
  const { inspectPublicHtml } = await import("../discover-reading.ts");
  // The Intercept pattern: free article with hasPart .emailwall popup.
  const emailwallJsonLd = JSON.stringify({
    "@type": "NewsArticle",
    isAccessibleForFree: true,
    hasPart: { "@type": "WebPageElement", isAccessibleForFree: false, cssSelector: ".emailwall" },
  });
  const interceptHtml = await page(`<script type="application/ld+json">${emailwallJsonLd}</script>`).text();
  assert.equal((await inspectPublicHtml(url, interceptHtml, false)).reason, "public_full");

  // Primary article isAccessibleForFree:false is strictly declared_paid.
  const paidHtml = await page(`<script type="application/ld+json">{"@type":"NewsArticle","isAccessibleForFree":false}</script>`).text();
  assert.equal((await inspectPublicHtml(url, paidHtml, false)).reason, "declared_paid");

  // Same-publisher canonical path (Mongabay) and verified single-source aliases (article-address.ts) pass.
  for (const [pageUrl, canonicalHref] of [
    ["https://news.mongabay.com/short-article/2026/12/forest-study", "https://news.mongabay.com/short-article/forest-study/"],
    ["https://www.bbc.co.uk/news/articles/c123456", "https://www.bbc.com/news/articles/c123456"],
    ["https://news.bbc.co.uk/news/articles/c123456", "https://www.bbc.com/news/articles/c123456"],
    ["https://edition.cnn.com/2026/12/20/world/story/index.html", "https://www.cnn.com/2026/12/20/world/story/index.html"],
    ["https://amp.cnn.com/2026/12/20/world/story/index.html", "https://www.cnn.com/2026/12/20/world/story/index.html"],
    ["https://uk.reuters.com/world/europe/story-2026-12-20/", "https://www.reuters.com/world/europe/story-2026-12-20/"],
    ["https://ca.reuters.com/world/americas/story-2026-12-20/", "https://www.reuters.com/world/americas/story-2026-12-20/"],
    ["https://vitalik.eth.limo/general/2026/12/20/essay.html", "https://vitalik.ca/general/2026/12/20/essay.html"],
  ]) {
    const htmlDoc = await page(`<link rel="canonical" href="${canonicalHref}">`).text();
    const res = await inspectPublicHtml(pageUrl, htmlDoc, false);
    assert.equal(res.reason, "public_full", pageUrl);
    assert.equal(res.article?.canonical_url, pageUrl);
  }

  // Cross-domain, homepage, and login/subscribe canonicals are rejected as access_denied.
  for (const badCanonical of [
    "https://other.example.org/essays/public",
    "https://aeon.co/",
    "https://aeon.co/login",
    "https://aeon.co/subscribe",
    "https://aeon.co/essays/public?token=1",
  ]) {
    const htmlDoc = await page(`<link rel="canonical" href="${badCanonical}">`).text();
    assert.equal((await inspectPublicHtml(url, htmlDoc, false)).reason, "access_denied", badCanonical);
  }

  // Navbar login form & __NEXT_DATA__ script login text do not kill free articles.
  const navbarAndScriptHtml = `<!doctype html><html><head><title>Light and art</title></head><body>
    <header><form><input type="password" name="pw"></form></header>
    <script id="__NEXT_DATA__" type="application/json">{"i18n":{"auth":"Please log in to continue reading"}}</script>
    <article><h1>Light and art</h1>${body}</article></body></html>`;
  assert.equal((await inspectPublicHtml(url, navbarAndScriptHtml, false)).reason, "public_full");
});

test("inspectRecoveryOrigin preserves distinct non-recoverable and recoverable failure reasons", async t => {
  const { inspectRecoveryOrigin } = await import("../discover-reading.ts");
  const checkWith = async (response) => {
    t.mock.method(globalThis, "fetch", async () => response.clone());
    return inspectRecoveryOrigin(url, {}, { stage: "free", sourceDomain: "aeon.co" });
  };

  for (const status of [401, 402, 404, 410, 451]) {
    assert.deepEqual(await checkWith(new Response(null, { status })), { reason: "stop", detail: `http_${status}` });
  }
  for (const status of [403, 520, 429]) {
    assert.deepEqual(await checkWith(new Response(null, { status })), { reason: `http_${status}` });
  }

  // Complete <200w brief -> short_article (non-recoverable).
  const briefHtml = `<!doctype html><html><head><title>Short Brief</title></head><body><article><h1>Short Brief</h1><p>This is a complete short editorial brief summarizing a single court filing from this morning.</p><p>No further text is needed for this quick dispatch.</p></article></body></html>`;
  assert.deepEqual(await checkWith(new Response(briefHtml, { headers: { "content-type": "text/html" } })), {
    reason: "stop",
    detail: "short_article",
  });

  // Thin JS shell -> js_shell (recoverable).
  const jsShellHtml = `<!doctype html><html><head><title>App</title><script src="/a.js"></script><script src="/b.js"></script><script src="/c.js"></script></head><body><div id="__next"></div><noscript>Please enable JavaScript to read this page.</noscript><script>${"x".repeat(25_000)}</script></body></html>`;
  assert.deepEqual(await checkWith(new Response(jsShellHtml, { headers: { "content-type": "text/html" } })), {
    reason: "js_shell",
  });

  // Declared paid -> declared_paid (non-recoverable).
  const paidRes = page('<script type="application/ld+json">{"@type":"NewsArticle","isAccessibleForFree":false}</script>');
  assert.deepEqual(await checkWith(paidRes), { reason: "stop", detail: "declared_paid" });
});

test("blind-review regression guards: metered paywall banner (>220w), WebPage/mainEntity JSON-LD, path continuity, and SSRF cover URLs", async () => {
  const { inspectPublicHtml, isSamePublisherArticleUrl, validProofCoverUrl } = await import("../discover-reading.ts");

  // Finding 1 (#41/#47): ~290-word metered previews (both .paywall-banner and CSS-module containers, 5-7 word publisher names) MUST fail closed.
  const atlanticUrl = "https://www.theatlantic.com/ideas/archive/2026/12/paid-feature/123456/";
  const previewParagraphs = Array.from({ length: 12 }, (_, i) =>
    `<p>Preview paragraph ${i} analyzes long-term macroeconomic trends, public policy institutions, and industrial investment patterns across North America and Europe.</p>`
  ).join("");
  for (const [label, gateHtml] of [
    ["Atlantic banner", '<div class="paywall-banner"><p>Subscribe to The Atlantic to continue reading.</p></div>'],
    ["Atlantic read full", '<div class="metered-gate"><p>Subscribe to The Atlantic to read the full article.</p></div>'],
    ["NYT CSS-module gate", '<div class="metered-gate"><p>Subscribe to The New York Times to continue reading.</p></div>'],
    ["Globe and Mail gate", '<div class="metered-gate"><p>Subscribe to The Globe and Mail to continue reading.</p></div>'],
    ["SCMP gate", '<div class="metered-gate"><p>Subscribe to South China Morning Post to continue reading.</p></div>'],
  ]) {
    const previewHtml = `<!doctype html><html><head><title>Paid Feature</title></head><body>
      <article><h1>Paid Feature</h1>${previewParagraphs}</article>
      ${gateHtml}
    </body></html>`;
    assert.equal((await inspectPublicHtml(atlanticUrl, previewHtml, false)).reason, "paywall_preview", label);
  }

  // Benign free article with a newsletter footer stays public_full.
  const freeNewsletterFooterHtml = `<!doctype html><html><head><title>Open Essay</title></head><body>
    <article><h1>Open Essay</h1>${body}</article>
    <footer><p>Subscribe to our free weekly newsletter for curated reading recommendations.</p></footer>
  </body></html>`;
  assert.equal((await inspectPublicHtml(url, freeNewsletterFooterHtml, false)).reason, "public_full");

  // Finding 2 (#47): multi-segment /section/... canonicals fail closed in inspectPublicHtml.
  const sectionCanonicalHtml = `<!doctype html><html><head><title>World Economy</title>
    <link rel="canonical" href="https://www.example.com/section/world/economy">
  </head><body><article><h1>World Economy</h1>${body}</article></body></html>`;
  assert.equal(
    (await inspectPublicHtml("https://www.example.com/2026/05/world-economy-report", sectionCanonicalHtml, false)).reason,
    "access_denied",
  );

  // Finding 2 (#41): WebPage, @graph WebPage+NewsArticle, and WebPage->mainEntity JSON-LD paid flags fail closed.
  for (const [label, jsonLd] of [
    ["WebPage", { "@type": "WebPage", isAccessibleForFree: false }],
    ["CreativeWork", { "@type": "CreativeWork", isAccessibleForFree: false }],
    [
      "@graph WebPage+NewsArticle",
      { "@graph": [{ "@type": "WebPage", isAccessibleForFree: false }, { "@type": "NewsArticle", headline: "Story" }] },
    ],
    [
      "WebPage->mainEntity",
      { "@type": "WebPage", mainEntity: { "@type": "NewsArticle", isAccessibleForFree: false } },
    ],
  ]) {
    const htmlDoc = await page(`<script type="application/ld+json">${JSON.stringify(jsonLd)}</script>`).text();
    assert.equal((await inspectPublicHtml(url, htmlDoc, false)).reason, "declared_paid", label);
  }

  // Finding 3 (#41) & Finding 2 (#47): isSamePublisherArticleUrl rejects subscription/register/paywall/section/subsection/1-segment-collapse/unrelated-article paths while preserving NPR dated /sections/... articles.
  const nytUrl = "https://www.nytimes.com/2026/12/23/world/climate-report.html";
  for (const badTarget of [
    "https://www.nytimes.com/subscription",
    "https://www.nytimes.com/subscription/all-access",
    "https://www.nytimes.com/register",
    "https://www.nytimes.com/paywall",
    "https://www.nytimes.com/pricing",
    "https://www.nytimes.com/checkout",
    "https://www.nytimes.com/join",
    "https://www.nytimes.com/section/world",
    "https://www.nytimes.com/section/business/economy",
    "https://www.nytimes.com/2026/12/23/world/completely-different-story.html",
  ]) {
    assert.equal(isSamePublisherArticleUrl(badTarget, nytUrl), false, badTarget);
  }
  assert.equal(
    isSamePublisherArticleUrl(
      "https://www.nytimes.com/section/business/economy",
      "https://www.nytimes.com/2026/05/01/business/economy-tariffs-report.html",
    ),
    false,
  );
  assert.equal(
    isSamePublisherArticleUrl(
      "https://www.economist.com/markets",
      "https://www.economist.com/finance-and-economics/2026/05/01/global-markets-turmoil",
    ),
    false,
  );
  assert.equal(
    isSamePublisherArticleUrl(
      "https://www.theguardian.com/climate",
      "https://www.theguardian.com/environment/2026/may/01/climate-policy-shift",
    ),
    false,
  );
  assert.equal(
    isSamePublisherArticleUrl(
      "https://www.npr.org/sections/health-shots/2026/05/01/123456789/vaccine-trial-results-updated",
      "https://www.npr.org/sections/health-shots/2026/05/01/123456789/vaccine-trial-results",
    ),
    true,
  );

  // Finding 4 (#41) & Finding 3 (#51): validProofCoverUrl enforces SSRF validation (blocks loopback/metadata/private hosts, non-HTTPS, and Photon-wrapped private/IP/localhost/internal hosts).
  for (const unsafeCover of [
    "https://127.0.0.1/secret.jpg",
    "https://169.254.169.254/latest/meta-data",
    "https://localhost/cover.png",
    "https://10.0.0.1/internal.jpg",
    "https://[::1]/cover.jpg",
    "https://i0.wp.com/169.254.169.254/latest/meta-data/img.jpg",
    "https://i0.wp.com/127.0.0.1/secret.jpg",
    "https://i0.wp.com/localhost/secret.jpg",
    "https://i0.wp.com/[::1]/secret.jpg",
    "https://i0.wp.com/secret.internal/cover.jpg",
    "https://i0.wp.com/host.local/cover.jpg",
    "https://user:pass@cdn.example.org/cover.jpg",
    "http://cdn.example.org/insecure.jpg",
  ]) {
    assert.equal(validProofCoverUrl(unsafeCover), null, unsafeCover);
  }
  assert.equal(validProofCoverUrl("https://cdn.example.org/images/editorial-hero.jpg"), "https://cdn.example.org/images/editorial-hero.jpg");
  assert.equal(validProofCoverUrl("https://i0.wp.com/cdn.example.org/images/editorial-hero.jpg"), "https://cdn.example.org/images/editorial-hero.jpg");

  // Parity (#59): inert <noscript>/<template> password inputs, microdata, and paid meta tags must not trigger stop/declared_paid.
  const inertNodesHtml = `<!doctype html><html><head><title>Open Essay</title></head><body>
    <article><h1>Open Essay</h1>${body}
      <noscript><form><input type="password"></form></noscript>
      <template>
        <form><input type="password"></form>
        <meta itemprop="isAccessibleForFree" content="false">
        <meta name="article:access" content="paid">
      </template>
    </article>
  </body></html>`;
  assert.equal((await inspectPublicHtml(url, inertNodesHtml, false)).reason, "public_full");

  // Parity (#63): whitespace-padded Microdata content=" false " fails closed as declared_paid.
  const paddedMicrodataHtml = await page('<meta itemprop="isAccessibleForFree" content=" false ">').text();
  assert.equal((await inspectPublicHtml(url, paddedMicrodataHtml, false)).reason, "declared_paid");
});
