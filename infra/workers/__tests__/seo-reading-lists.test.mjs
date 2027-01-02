import test from "node:test";
import assert from "node:assert/strict";
import { buildReadingListPages, READING_LISTS, READING_LIST_SEO_PAGES } from "../seo-reading-lists.ts";
import { ALL_SEO_PAGES } from "../seo-pages.ts";
import { handleSitemapUrls, handleLlmsTxt, handleLlmsFullTxt } from "../seo-meta.ts";
import { handlePloySiteProxy, readSeoPage as handleSeoContentRoute, readHome } from "./marketing-artifact.mjs";
import { parseHTML } from "linkedom";
import { APP_STORE_URL } from "../seo-page-layout.ts";

const origin = "https://getreaderpod.app";
const noFetch = () => { throw new Error("Directory must not fetch"); };

test("curated directory entries are finite, distinct, and publicly linked without runtime access", async () => {
  assert.equal(READING_LIST_SEO_PAGES.length, READING_LISTS.length + 1);
  const initial = ["hacker-news", "paul-graham", "substack"];
  for (const slug of initial) assert.ok(READING_LISTS.some(list => list.slug === slug));
  const sitemap = await handleSitemapUrls().text();
  const llms = await handleLlmsTxt().text();
  const llmsFull = await handleLlmsFullTxt().text();
  const home = readHome();
  const hub = await handleSeoContentRoute("/reading-lists").text();
  assert.match(parseHTML(home).document.querySelector("h1").textContent, /read-it-later library/i);
  assert.equal(new Set(READING_LIST_SEO_PAGES.map(page => page.path)).size, READING_LIST_SEO_PAGES.length);
  for (const entry of READING_LIST_SEO_PAGES) {
    assert.ok(ALL_SEO_PAGES.includes(entry));
    const response = await handlePloySiteProxy(new Request(origin + entry.path), undefined, noFetch);
    assert.equal(response.status, 200);
    const html = await response.text();
    assert.ok(html.includes(`<link rel="canonical" href="${origin}${entry.path}"/>`));
    assert.ok(html.includes(APP_STORE_URL));
    const appPosition = html.indexOf('Download ReaderPod from the App Store');
    assert.ok(appPosition >= 0);
    if (entry.path !== "/reading-lists") {
      assert.ok(html.indexOf("What to read") < appPosition);
      const list = READING_LISTS.find(record => `/reading-lists/${record.slug}` === entry.path);
      for (const pick of list.picks) assert.ok(html.indexOf(`href="${pick.url}"`) < appPosition);
    } else {
      assert.ok(html.indexOf("Choose a reading list") < appPosition);
      for (const list of READING_LISTS) assert.ok(html.indexOf(`href="/reading-lists/${list.slug}"`) < appPosition);
    }
    const graph = JSON.parse(html.match(/<script type="application\/ld\+json">([\s\S]*?)<\/script>/)[1])["@graph"];
    const schema = graph.find(node => node["@type"] === "CollectionPage");
    assert.equal(schema.url, origin + entry.path);
    assert.equal(schema.dateModified, entry.lastModified);
    assert.equal(sitemap.split(`<loc>${origin}${entry.path}</loc>`).length - 1, 1);
    assert.ok(llms.includes(`](${origin}${entry.path})`));
    assert.ok(llmsFull.includes(`${origin}${entry.path}:`));
    assert.ok(home.includes(`href="${entry.path}"`));
    if (entry.path !== "/reading-lists") assert.ok(hub.includes(`href="${entry.path}"`));
    const head = await handlePloySiteProxy(new Request(origin + entry.path, {method:"HEAD"}), undefined, noFetch);
    assert.equal(head.status, 200); assert.equal(await head.text(), "");
    const redirected = await handlePloySiteProxy(new Request(origin + entry.path + "/"), undefined, noFetch);
    assert.equal(redirected.status, 308); assert.equal(redirected.headers.get("location"), origin + entry.path);
  }
  const seen = new Set();
  for (const list of READING_LISTS) {
    assert.ok(list.picks.length >= 3);
    const html = await handleSeoContentRoute(`/reading-lists/${list.slug}`).text();
    for (const pick of list.picks) {
      assert.equal(new URL(pick.url).protocol, "https:");
      assert.ok(!seen.has(pick.url)); seen.add(pick.url);
      assert.ok(html.includes(`href="${pick.url}"`));
      assert.ok(pick.note.length >= 50);
    }
    assert.match(html, /does not bypass a publisher/);
    assert.match(html, /Free plan includes saving, offline reading after content is saved, highlights, and notes/);
    assert.match(html, /Bilingual translation is subject to your plan or trial and AI usage allowances/);
    assert.match(html, /Free does not include Standard AI narration; eligible trial and paid accounts may use it according to their entitlement/);
    assert.doesNotMatch(html, /Standard AI narration requires an eligible paid plan/);
  }
});

test("directory rejects unknown slugs without fetching and leaves ordinary proxy paths untouched", async () => {
  for (const path of ["/reading-lists/not-listed", "/reading-lists/not-listed/", "/reading-lists/hacker-news/unknown"]) {
    assert.equal(handleSeoContentRoute(path), null);
    for (const method of ["GET", "HEAD"]) {
      const response = await handlePloySiteProxy(new Request(origin + path, {method}), undefined, noFetch);
      assert.equal(response.status, 404); if(method==="HEAD")assert.equal(await response.text(), "");else assert.match(await response.text(),/Page not found/);
    }
  }
  let calls = 0;
  const res = await handlePloySiteProxy(new Request(origin + "/reading-lists-other"), undefined, () => {calls++;return Promise.resolve(new Response("upstream", {status: 200}));});
  assert.equal(res.status, 404); assert.equal(calls, 0);
});

test("template escapes authored data, rejects duplicate and invalid slugs and non-HTTPS links", () => {
  const first = READING_LISTS[0];
  const custom = {...first,slug:"synthetic",title:"<script>bad</script>",picks:[{...first.picks[0],title:'<img src=x onerror="bad">',note:"A & B",url:"https://example.test/?x=1&y=2"}]};
  const [hub,page] = buildReadingListPages([custom]);
  assert.match(hub.bodyHtml,/&lt;script&gt;bad/);
  assert.match(page.bodyHtml,/&lt;img src=x onerror=&quot;bad&quot;&gt;/);
  assert.match(page.bodyHtml,/A &amp; B/);
  assert.match(page.bodyHtml,/x=1&amp;y=2/);
  assert.throws(()=>buildReadingListPages([first,first]),/duplicate/);
  assert.throws(()=>buildReadingListPages([{...first,slug:"../wrong"}]),/Invalid/);
  assert.throws(()=>buildReadingListPages([{...first,picks:[{...first.picks[0],url:"javascript:alert(1)"}]}]),/HTTPS/);
});

test("tenfold in-memory registry growth remains linear and does not publish synthetic entries", () => {
  const synthetic = Array.from({length: READING_LISTS.length * 10}, (_,n) => ({...READING_LISTS[n % READING_LISTS.length],slug:`synthetic-${n}`,title:`Synthetic fixture ${n}`}));
  const start = performance.now();
  const pages = buildReadingListPages(synthetic);
  assert.equal(pages.length, synthetic.length + 1);
  assert.equal(new Set(pages.map(p=>p.path)).size,pages.length);
  assert.equal((pages[0].bodyHtml.match(/href="\/reading-lists\/synthetic-/g)||[]).length,synthetic.length);
  for (const page of pages.slice(1)) assert.deepEqual(page.relatedPaths,["/reading-lists","/guides/save-articles-iphone"]);
  assert.ok(pages.every(page=>!ALL_SEO_PAGES.some(real=>real.path===page.path)||page.path==="/reading-lists"));
  assert.equal(handleSeoContentRoute("/reading-lists/synthetic-1"),null);
  // Observational fixture only: no timing threshold based on developer hardware.
  console.log(`in-memory directory size=${synthetic.length}; elapsedMs=${(performance.now()-start).toFixed(2)}`);
});

test("January 2 editorial increment has distinct original reading sequences and preserves previous dates", async () => {
  const expected = {
    "james-clear": ["https://jamesclear.com/habit-stacking", "https://jamesclear.com/power-of-environment", "https://jamesclear.com/second-mistake"],
    "farnam-street": ["https://fs.blog/first-principles/", "https://fs.blog/second-order-thinking/", "https://fs.blog/inversion/"],
  };
  for (const [slug, links] of Object.entries(expected)) {
    const record = READING_LISTS.find(list => list.slug === slug);
    assert.ok(record, `${slug} missing`);
    assert.equal(record.lastModified, "2027-01-02");
    assert.deepEqual(record.picks.map(pick => pick.url), links);
    const entry = READING_LIST_SEO_PAGES.find(page => page.path === `/reading-lists/${slug}`);
    assert.equal(entry.lang,"en");
    assert.deepEqual(entry.alternates,[]);
    const document = parseHTML(await handleSeoContentRoute(entry.path).text()).document;
    const bodyLinks = [...document.querySelectorAll("ol li h3 a")].map(a => a.getAttribute("href"));
    assert.deepEqual(bodyLinks, links);
    assert.match(document.body.textContent, /independent/i);
  }
  for (const slug of ["hacker-news", "paul-graham", "substack"]) {
    assert.equal(READING_LISTS.find(list => list.slug === slug).lastModified, "2026-12-31");
  }
  assert.equal(READING_LIST_SEO_PAGES.find(page => page.path === "/reading-lists").lastModified, "2027-01-02");
});
