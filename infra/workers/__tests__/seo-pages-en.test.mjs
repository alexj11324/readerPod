import assert from "node:assert/strict";
import test from "node:test";
import { EN_SEO_PAGES } from "../seo-pages-en.ts";

const EXPECTED_PAGES = [
  { path: "/guides/free-read-it-later-app-iphone", schemaType: "Article" },
  { path: "/guides/save-articles-iphone", schemaType: "Article" },
  { path: "/guides", schemaType: "CollectionPage" },
  { path: "/alternatives/pocket", schemaType: "Article" },
  { path: "/alternatives/omnivore", schemaType: "Article" },
  { path: "/compare/readwise-reader", schemaType: "Article" },
  { path: "/compare/matter", schemaType: "Article" },
  { path: "/bilingual-reading", schemaType: "Article" },
  { path: "/listen-to-articles", schemaType: "Article" },
  { path: "/guides/rss-newsletter-reader-iphone", schemaType: "Article" },
  { path: "/guides/ai-reading-assistant-folio", schemaType: "Article" },
];

const BILINGUAL_ALTERNATES = {
  "/guides/rss-newsletter-reader-iphone": [
    { hreflang: "en", href: "https://getreaderpod.app/guides/rss-newsletter-reader-iphone" },
    { hreflang: "zh-Hans", href: "https://getreaderpod.app/zh/rss-newsletter-reader-iphone" },
    { hreflang: "x-default", href: "https://getreaderpod.app/guides/rss-newsletter-reader-iphone" },
  ],

  "/guides/save-articles-iphone": [
    { hreflang: "en", href: "https://getreaderpod.app/guides/save-articles-iphone" },
    { hreflang: "zh-Hans", href: "https://getreaderpod.app/zh/save-articles-iphone" },
    { hreflang: "x-default", href: "https://getreaderpod.app/guides/save-articles-iphone" },
  ],
  "/alternatives/pocket": [
    { hreflang: "en", href: "https://getreaderpod.app/alternatives/pocket" },
    { hreflang: "zh-Hans", href: "https://getreaderpod.app/zh/pocket-alternative" },
    { hreflang: "x-default", href: "https://getreaderpod.app/alternatives/pocket" },
  ],
  "/bilingual-reading": [
    { hreflang: "en", href: "https://getreaderpod.app/bilingual-reading" },
    { hreflang: "zh-Hans", href: "https://getreaderpod.app/zh/bilingual-reading" },
    { hreflang: "x-default", href: "https://getreaderpod.app/bilingual-reading" },
  ],
  "/listen-to-articles": [
    { hreflang: "en", href: "https://getreaderpod.app/listen-to-articles" },
    { hreflang: "zh-Hans", href: "https://getreaderpod.app/zh/listen-to-articles" },
    { hreflang: "x-default", href: "https://getreaderpod.app/listen-to-articles" },
  ],
};

const VOID_HTML_TAGS = new Set(["meta", "br", "hr", "img", "link", "input", "source", "wbr", "col", "col"]);

function stripHtmlToText(html) {
  return html
    .replace(/<[^>]+>/g, " ")
    .replace(/&amp;/g, "&")
    .replace(/&rarr;/g, "->")
    .replace(/&rsquo;/g, "'")
    .replace(/&nbsp;/g, " ")
    .replace(/\s+/g, " ")
    .trim();
}

function countWords(text) {
  const cleaned = text.trim();
  if (!cleaned) return 0;
  return cleaned.split(/\s+/).length;
}

function collectAllText(page) {
  const parts = [
    page.title,
    page.metaDescription,
    page.eyebrow,
    page.h1,
    page.lead,
    stripHtmlToText(page.bodyHtml),
    page.ctaHeading ?? "",
    page.ctaBody ?? "",
    ...page.breadcrumbs.map((b) => b.name),
    ...(page.quickAnswers ?? []).flatMap((qa) => [qa.question, qa.answer]),
  ];
  return parts.join("\n");
}

function collectBodyAndFaqWords(page) {
  const faqText = (page.quickAnswers ?? [])
    .map((qa) => `${qa.question} ${qa.answer}`)
    .join(" ");
  return countWords(`${stripHtmlToText(page.bodyHtml)} ${faqText}`);
}

function assertBalancedHtmlTags(route, html) {
  const stack = [];
  for (const match of html.matchAll(/<\/?([a-zA-Z0-9]+)\b[^>]*>/g)) {
    const token = match[0];
    const tag = match[1].toLowerCase();
    if (VOID_HTML_TAGS.has(tag) || token.endsWith("/>")) continue;
    if (token.startsWith("</")) {
      const opened = stack.pop();
      assert.equal(opened, tag, `${route}: mismatched closing tag </${tag}> (expected </${opened}>)`);
    } else {
      stack.push(tag);
    }
  }
  assert.deepEqual(stack, [], `${route}: unclosed HTML tags: ${stack.join(", ")}`);
}

test("all 11 expected English SEO/AEO pages exist with valid metadata, uniqueness, and SEO length bounds", () => {
  assert.equal(EN_SEO_PAGES.length, EXPECTED_PAGES.length);

  const byPath = new Map(EN_SEO_PAGES.map((p) => [p.path, p]));
  assert.equal(byPath.size, EXPECTED_PAGES.length, "All page paths must be unique");

  const titles = new Set();
  const descriptions = new Set();

  for (const expected of EXPECTED_PAGES) {
    const page = byPath.get(expected.path);
    assert.ok(page, `Missing expected SEO page: ${expected.path}`);
    assert.equal(page.lang, "en", `${expected.path} must have lang "en"`);
    assert.equal(page.schemaType, expected.schemaType, `${expected.path} schemaType mismatch`);
    const expectedPublished = ["/guides/save-articles-iphone", "/guides/free-read-it-later-app-iphone"].includes(expected.path) ? "2026-12-31" : "2026-12-23";
    assert.equal(page.lastModified, "2026-12-31", `${expected.path} lastModified mismatch`);
    assert.equal(page.firstPublished, expected.schemaType === "Article" ? expectedPublished : undefined);

    assert.ok(
      page.title.length >= 25 && page.title.length <= 68,
      `${expected.path} title length ${page.title.length} outside 25-68 chars: "${page.title}"`
    );
    assert.ok(
      page.metaDescription.length >= 110 && page.metaDescription.length <= 165,
      `${expected.path} metaDescription length ${page.metaDescription.length} outside 110-165 chars`
    );

    assert.ok(!titles.has(page.title), `Duplicate title: ${page.title}`);
    assert.ok(!descriptions.has(page.metaDescription), `Duplicate metaDescription on ${expected.path}`);
    titles.add(page.title);
    descriptions.add(page.metaDescription);

    assert.ok(page.eyebrow.trim().length > 0, `${expected.path} eyebrow must be non-empty`);
    assert.ok(page.h1.trim().length > 0, `${expected.path} h1 must be non-empty`);
    assert.ok(page.lead.trim().length > 0, `${expected.path} lead must be non-empty`);
    assert.ok(page.breadcrumbs.length >= 2, `${expected.path} must define breadcrumbs`);
    assert.equal(page.breadcrumbs[0].path, "/", `${expected.path} breadcrumbs must start at /`);
    assert.equal(
      page.breadcrumbs[page.breadcrumbs.length - 1].path,
      expected.path,
      `${expected.path} breadcrumbs must end at ${expected.path}`
    );
    assert.ok((page.quickAnswers?.length ?? 0) >= 3, `${expected.path} must include at least 3 quickAnswers`);
  }

  // /guides hub must link to all 10 English articles and the /zh hub
  const hub = byPath.get("/guides");
  for (const expected of EXPECTED_PAGES) {
    if (expected.path === "/guides") continue;
    assert.ok(
      hub.bodyHtml.includes(`href="${expected.path}"`),
      `/guides hub must link to ${expected.path}`
    );
  }
  assert.ok(hub.bodyHtml.includes('href="/zh"'), "/guides hub must link to /zh Chinese hub");
});

test("zero em-dashes, zero banned engineering jargon, and zero AI slop clichés across all pages", () => {
  const BANNED_JARGON = [
    /\bREST\s+API\b/i,
    /\bAPI\s+Token\b/i,
    /\bAPI\s+Access\b/i,
    /\bCLI\b/,
    /\bTextKit\s*2\b/i,
    /\bGRDB\b/i,
    /\bCloudflare\s+R2\b/i,
    /\bDefuddle\b/i,
    /\bRSSHub\b/i,
    /\bStoreKit\s*2\b/i,
    /\bClerk\b/,
    /\bRevenueCat\b/i,
    /\bPostHog\b/i,
    /\bSwiftUI\b/,
    /\bAVQueuePlayer\b/,
    /PrivacyInfo\.xcprivacy/i,
    /\bCo[-\s]?Reader\b/i,
    /\b(safari|firefox)\s+extension\b/i,
    /\bOPML\s+ZIP\b/i,
  ];

  const FORBIDDEN_SLOP = [
    /\bcrafted\b/i,
    /\belevate\b/i,
    /\bzero\s+clutter\b/i,
    /\bunlock\s+your\s+potential\b/i,
    /\breimagine\b/i,
    /\bsupercharge\b/i,
    /\bgame[-\s]?changer\b/i,
    /\bdelve\b/i,
    /\btapestry\b/i,
    /\bbuilt\s+to\s+stay\s+out\s+of\s+your\s+way\b/i,
    /\breally\b/i,
    /\bjust\b/i,
    /\bsimply\b/i,
    /\btruly\b/i,
    /\beffortlessly\b/i,
    /\bseamlessly\b/i,
    /\bdeeply\b/i,
    /\bliterally\b/i,
    /\bgenuinely\b/i,
    /\bhonestly\b/i,
    /\bactually\b/i,
    /\bfundamentally\b/i,
    /\binherently\b/i,
    /\binevitably\b/i,
    /\binterestingly\b/i,
    /\bimportantly\b/i,
    /\bcrucially\b/i,
    /\bunpack\b/i,
    /\bdeep\s+dive\b/i,
    /\bdouble\s+down\b/i,
    /\blean\s+into\b/i,
    /\bat\s+its\s+core\b/i,
    /\bwhen\s+it\s+comes\s+to\b/i,
    /\bit['’]s\s+worth\s+noting\b/i,
    /\bin\s+today['’]s\b/i,
    /\bhere['’]s\s+the\s+thing\b/i,
    /\blet\s+that\s+sink\s+in\b/i,
  ];

  for (const page of EN_SEO_PAGES) {
    const allText = collectAllText(page);
    assert.ok(!allText.includes("—"), `${page.path} must contain ZERO em-dashes (—)`);
    assert.ok(!page.bodyHtml.includes("&mdash;"), `${page.path} must contain ZERO &mdash; entities`);
    assert.ok(!page.bodyHtml.includes("&#8212;"), `${page.path} must contain ZERO &#8212; entities`);

    for (const pattern of BANNED_JARGON) {
      // Co-Reader is an externally documented product name, not ReaderPod engineering jargon.
      const comparisonWithMatter = ["/guides", "/alternatives/pocket", "/alternatives/omnivore", "/compare/matter"].includes(page.path);
      const text = comparisonWithMatter && pattern.source === /\bCo[-\s]?Reader\b/i.source
        ? allText.replaceAll("Co-Reader", "")
        : allText;
      assert.doesNotMatch(text, pattern, `${page.path} contains banned engineering jargon matching ${pattern}`);
    }
    for (const pattern of FORBIDDEN_SLOP) {
      assert.doesNotMatch(allText, pattern, `${page.path} contains forbidden AI slop matching ${pattern}`);
    }
  }
});

test("every Article page has >= 750 words and valid balanced HTML structure without embedded <h1>", () => {
  for (const page of EN_SEO_PAGES) {
    assertBalancedHtmlTags(page.path, page.bodyHtml);
    assert.match(page.bodyHtml, /<h2\b[^>]*>.+?<\/h2>/, `${page.path} bodyHtml must contain at least one <h2>`);
    assert.doesNotMatch(page.bodyHtml, /<h1\b/i, `${page.path} bodyHtml must NOT contain <h1>`);
    assert.match(page.bodyHtml, /<table>[\s\S]+?<\/table>/, `${page.path} bodyHtml must contain a structured <table>`);

    const words = collectBodyAndFaqWords(page);
    if (page.schemaType === "Article") {
      assert.ok(
        words >= 750,
        `${page.path} has only ${words} words (minimum 750 required for Article pages)`
      );
    } else {
      assert.ok(words >= 300, `${page.path} hub has only ${words} words`);
    }

    // Verify relatedPaths all resolve to valid EN SEO paths
    const validPaths = new Set(EN_SEO_PAGES.map((p) => p.path));
    for (const rel of page.relatedPaths ?? []) {
      assert.ok(validPaths.has(rel), `${page.path} relatedPath "${rel}" is not a registered EN SEO page`);
      assert.notEqual(rel, page.path, `${page.path} must not self-reference in relatedPaths`);
    }
  }
});

test("bidirectional hreflang alternates on all translated guides are exact", () => {
  const byPath = new Map(EN_SEO_PAGES.map((p) => [p.path, p]));

  for (const [path, expectedAlternates] of Object.entries(BILINGUAL_ALTERNATES)) {
    const page = byPath.get(path);
    assert.ok(page, `Missing bilingual page ${path}`);
    assert.deepEqual(
      page.alternates,
      expectedAlternates,
      `${path} alternates must match exact en / zh-Hans / x-default contract`
    );
  }

  for (const page of EN_SEO_PAGES) {
    if (!(page.path in BILINGUAL_ALTERNATES)) {
      assert.deepEqual(page.alternates, [], `${page.path} is EN-only and must not declare broken zh alternates`);
    }
  }
});

test("pricing, quotas, and product naming strictly match .agents/product-marketing.md", () => {
  const STALE_OR_WRONG_PRICES = [
    /\$4\.99/,
    /\$7\.99/,
    /\$12\.99/,
    /\$14\.99/,
    /\$29\.99/,
    /\$99\/(?:yr|year)/i,
    /\$199\/(?:yr|year)/i,
    /unlimited\s+(?:bilingual\s+)?translation/i,
    /unlimited\s+Folio/i,
    /Standard\s+(?:AI\s+)?voices\s+(?:included\s+)?on\s+Free/i,
    /100\s+RSS\s+feeds/i,
    /1,000\s+RSS\s+feeds/i,
  ];

  for (const page of EN_SEO_PAGES) {
    const allText = collectAllText(page);
    for (const bad of STALE_OR_WRONG_PRICES) {
      assert.doesNotMatch(allText, bad, `${page.path} contains wrong pricing or quota claim matching ${bad}`);
    }
    // A task guide for free saving does not need a duplicate subscription comparison.
    // Keep the existing pricing and Folio assertions on all preexisting guides.
    if (page.path === "/guides/save-articles-iphone") {
      assert.match(allText, /free Safari Reading List/);
      assert.match(page.bodyHtml, /https:\/\/support.apple.com\/guide\/iphone\/save-pages-to-a-reading-list-iph1a4721132\/27\/ios\/27/);
      assert.match(allText, /Free plan includes saving, offline reading/);
      assert.match(allText, /AI narration is available with an eligible paid plan or trial/);
      assert.match(allText, /You need an account/);
      assert.match(allText, /saving its URL does not grant you access/);
      assert.match(allText, /Saving a link and having the entire article available offline are separate steps/);
      assert.match(allText, /Save to ReaderPod/);
      assert.match(allText, /Read Now & Save/);
      const saveHelpItems = [...page.bodyHtml.matchAll(/<li>([\s\S]*?)<\/li>/g)].map((match) => stripHtmlToText(match[1]));
      const needsHandoff = saveHelpItems.find((item) => item.startsWith("If the Share Sheet says Not Saved Yet"));
      const failedOffline = saveHelpItems.find((item) => item.startsWith("If the Share Sheet says Couldn't Save Offline"));
      assert.ok(needsHandoff, "Not Saved Yet must have its own recovery step");
      assert.match(needsHandoff, /Read Now & Save/);
      assert.doesNotMatch(needsHandoff, /Retry Offline Save/);
      assert.ok(failedOffline, "Couldn't Save Offline must have its own recovery step");
      assert.match(failedOffline, /Retry Offline Save/);
      assert.match(failedOffline, /Read Now & Save/);
      continue;
    }
    if (page.path === "/guides/free-read-it-later-app-iphone") {
      assert.match(allText, /Free \(\$0\)/);
      assert.match(allText, /up to 15 distinct translated articles and 30 Folio queries per month/);
      assert.match(allText, /separate daily and monthly AI usage allowances/);
      assert.match(allText, /eligible new account.*7-day trial/);
      assert.match(page.bodyHtml, /href="\/terms"/);
      continue;
    }
    assert.match(allText, /\bFolio\b/, `${page.path} must reference canonical Folio naming`);
    // Every preexisting pricing guide must cite accurate ReaderPod Plus & Pro USD rates
    assert.match(allText, /\$9\.99/, `${page.path} must state accurate Plus monthly price ($9.99)`);
    assert.match(allText, /\$83\.99/, `${page.path} must state accurate Plus annual price ($83.99)`);
    assert.match(allText, /\$19\.99/, `${page.path} must state accurate Pro monthly price ($19.99)`);
    assert.match(allText, /\$143\.99/, `${page.path} must state accurate Pro annual price ($143.99)`);
    assert.match(allText, /7-day/i, `${page.path} must accurately describe the 7-day free trial`);
  }

  // Spot-check exact canonical quotas on their owning pages
  const byPath = new Map(EN_SEO_PAGES.map((p) => [p.path, p]));

  const hubText = collectAllText(byPath.get("/guides"));
  for (const token of ["50", "500", "2,000", "15/month", "150/month", "500/month", "30/month", "200/month", "600/month", "5h/month", "5 requests/day"]) {
    assert.ok(hubText.includes(token), `/guides plan table missing exact quota token: ${token}`);
  }

  const bilingualText = collectAllText(byPath.get("/bilingual-reading"));
  assert.match(bilingualText, /15 unique articles\/month/);
  assert.match(bilingualText, /150 unique articles\/month/);
  assert.match(bilingualText, /500 unique articles\/month/);

  const listenText = collectAllText(byPath.get("/listen-to-articles"));
  assert.match(listenText, /Unlimited Standard AI voices/i);
  assert.match(listenText, /5 hours\/month of Frontier AI voices/i);

  const rssText = collectAllText(byPath.get("/guides/rss-newsletter-reader-iphone"));
  assert.match(rssText, /@mail\.getreaderpod\.app/);
  assert.match(rssText, /Up to 50 feeds/);
  assert.match(rssText, /Up to 500 feeds/);
  assert.match(rssText, /Up to 2,000 feeds/);

  const folioText = collectAllText(byPath.get("/guides/ai-reading-assistant-folio"));
  assert.match(folioText, /30 queries\/month/);
  assert.match(folioText, /200 queries\/month/);
  assert.match(folioText, /600 queries\/month/);
  assert.match(folioText, /5 requests\/day/);
});

test("comparison pages acknowledge current competitor reading and library tools with official references", async () => {
  const { ALL_SEO_PAGES } = await import("../seo-pages.ts");
  const { readSeoPage: handleSeoContentRoute } = await import("./marketing-artifact.mjs");
  for (const path of ["/compare/matter", "/alternatives/pocket", "/alternatives/omnivore", "/zh/pocket-alternative"]) {
    const response = handleSeoContentRoute(path, ALL_SEO_PAGES);
    assert.equal(response.status, 200);
    const html = await response.text();
    assert.match(html, /Co-Reader/);
    assert.ok(html.includes('href="https://www.getmatter.com/"'), path + ": Matter source missing");
    assert.ok(html.includes('href="https://github.com/getmatterapp/matter-mac"'), path + ": Mac beta reference missing");
  }
  // Match the factual cells, not incidental terms in unrelated copy or navigation.
  function cellsFor(html, label) {
    const rows = [...html.matchAll(/<tr>([\s\S]*?)<\/tr>/g)];
    const row = rows.map(match => [...match[1].matchAll(/<td>([\s\S]*?)<\/td>/g)].map(cell => cell[1]))
      .find(cells => cells[0] === label);
    assert.ok(row, `Expected comparison table row: ${label}`);
    return row;
  }
  const matter = await handleSeoContentRoute("/compare/matter").text();
  assert.match(cellsFor(matter, "Platforms")[2], /href="https:\/\/github\.com\/getmatterapp\/matter-mac">Mac beta/);
  assert.match(cellsFor(matter, "AI reading assistant")[2], /href="https:\/\/www\.getmatter\.com\/">Co-Reader<\/a>.*Perplexity/);
  const matterIntegrations = cellsFor(matter, "External AI &amp; highlight workflows")[2];
  assert.ok(matterIntegrations.includes('href="https://docs.getmatter.com/api/authentication"'));
  assert.ok(matterIntegrations.includes('href="https://github.com/getmatterapp/matter-cli"'));
  const answer = matter.match(/<h3\b[^>]*>How is ReaderPod different from Matter\?<\/h3>\s*<p\b[^>]*>([\s\S]*?)<\/p>/)?.[1];
  assert.match(answer, /Both apps offer AI reading assistance.*Co-Reader.*Pro library API.*side-by-side bilingual translation/);
  const matterMeta = matter.match(/<meta name="description" content="([^"]+)"\s*\/>/)?.[1];
  assert.match(matterMeta, /Co-Reader, Mac beta/);
  const zh = await handleSeoContentRoute("/zh/pocket-alternative").text();
  assert.match(cellsFor(zh, "主力平台")[3], /matter-mac">Mac 测试版/);
  assert.match(cellsFor(zh, "文章内 AI 伴读")[3], /Co-Reader.*Perplexity/);
  assert.match(cellsFor(zh, "逐段双语对照翻译")[2], /Quick Lookup.*1–3 个词/);
  assert.ok(matter.includes('href="https://docs.getmatter.com/api/authentication"'));
  assert.ok(matter.includes('href="https://github.com/getmatterapp/matter-cli"'));
  assert.match(matter, /account-scoped personal token/);
  assert.doesNotMatch(matter, /rather than an in-reader Q&amp;A assistant/);
  for (const path of ["/compare/readwise-reader", "/alternatives/pocket", "/alternatives/omnivore", "/zh/pocket-alternative"]) {
    const html = await handleSeoContentRoute(path).text();
    assert.match(html, /Quick Lookup/);
    assert.ok(html.includes('href="https://docs.readwise.io/reader/guides/ghostreader/quick-lookup"'), path);
    assert.doesNotMatch(html, /Requires manual Ghostreader prompts|Manual AI prompt workflows|需借助外部工具或自定义提示词/);
  }
  for (const [path, label] of [
    ["/compare/readwise-reader", "Bilingual side-by-side reading"],
    ["/alternatives/pocket", "Side-by-side bilingual translation"],
    ["/alternatives/omnivore", "Bilingual translation &amp; AI audio"],
  ]) {
    const html = await handleSeoContentRoute(path).text();
    assert.match(cellsFor(html, label)[2], /Quick Lookup.*1–3 words on mobile/, path);
  }
  const readwise = await handleSeoContentRoute("/compare/readwise-reader").text();
  assert.match(cellsFor(readwise, "In-reader AI assistant")[2], /Ghostreader document chat.*Global Ghostreader/);
  assert.match(cellsFor(readwise, "Highlight ecosystem")[2], /Readwise MCP/);
  const readwiseMeta = readwise.match(/<meta name="description" content="([^"]+)"\s*\/>/)?.[1];
  assert.match(readwiseMeta, /Ghostreader chat, Quick Lookup, MCP/);
  assert.ok(readwise.includes('href="https://docs.readwise.io/reader/guides/ghostreader/chat"'));
  assert.ok(readwise.includes('href="https://docs.readwise.io/reader/guides/ghostreader/global"'));
  assert.ok(readwise.includes('href="https://docs.readwise.io/tools/mcp"'));
  assert.match(readwise, /Global Ghostreader/);
  const { handleLlmsTxt } = await import("../seo-meta.ts");
  const llms = await handleLlmsTxt().text();
  const matterSummary = llms.split("\n").find(line => line.includes("/compare/matter)"));
  const readwiseSummary = llms.split("\n").find(line => line.includes("/compare/readwise-reader)"));
  assert.match(matterSummary, /Co-Reader/);
  assert.match(readwiseSummary, /Quick Lookup/);
  assert.match(readwiseSummary, /MCP/);
});
