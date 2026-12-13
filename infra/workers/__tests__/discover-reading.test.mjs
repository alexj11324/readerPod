import { test } from "node:test";
import assert from "node:assert/strict";
import { readPublicArticle, runReadingJob } from "../discover-reading.ts";
import { reviewedArticle, readingKey } from "../public-reading.ts";

const url = "https://aeon.co/essays/public";
const body = Array.from({ length: 12 }, (_, i) =>
  `<p>Chapter ${i} describes the relationship between science and art. During the Renaissance many people studied how light changed with distance, time and the seasons.</p>`).join("");
function page(meta="", content=body) {
  return new Response(`<!doctype html><html><head><title>Light and art</title>${meta}</head><body><article><h1>Light and art</h1>${content}</article></body></html>`,{headers:{"content-type":"text/html"}});
}

test("reviewed article paths only, no restricted publishers, previews or tokens", () => {
  for (const bad of ["https://fortune.com/article/free", "https://www.reuters.com/world/item", "https://apnews.com/article/item", url+"?token=1",url+"/preview",url.replace("aeon.co","aeon.co.evil.org")]) assert.equal(reviewedArticle(bad),false);
});

test("anonymous article, restricted long page, redirect, short text and invalidation", async t => {
  let response;
  t.mock.method(globalThis,"fetch",async (target,init)=>{
    assert.equal(target,url);
    assert.equal(init.redirect,"manual");
    assert.equal(init.credentials,"omit");
    return response;
  });
  const cache = new Map();
  const env = { IMPORT_QUEUE:{}, CONTENT_BUCKET:{put:(k,v)=>cache.set(k,v),delete:k=>cache.delete(k)} };
  response = page();
  await runReadingJob(env,{kind:"discover_reading",urls:[url]});
  assert.equal(JSON.parse(cache.get(readingKey(url))).access_state,"public_full");
  response = page('<script type="application/ld+json">{"@type":"NewsArticle","isAccessibleForFree":false}</script>');
  await runReadingJob(env,{kind:"discover_reading",urls:[url]});
  assert.equal(cache.size,0);
  response = new Response(null,{status:302,headers:{location:"https://example.com/"}});
  assert.equal(await readPublicArticle(url,{}),null);
  response = page("","<p>Short excerpt only</p>");
  assert.equal(await readPublicArticle(url,{}),null);
});
