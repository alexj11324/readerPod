import assert from "node:assert/strict";
import test from "node:test";
import { XMLParser, XMLValidator } from "fast-xml-parser";
import { handlePublicSiteRoute } from "../legal-pages.ts";
import {
  enrichHomepageHtml,
  handleLlmsFullTxt,
  handleLlmsTxt,
  handleRobotsTxt,
  handleSeoMetaRoute,
  handleSitemapIndex,
  handleSitemapRedirect,
  handleSitemapUrls,
} from "../seo-meta.ts";
import { APP_STORE_URL, ORGANIZATION_SAME_AS, PRODUCT_HUNT_URL, renderSeoPage } from "../seo-page-layout.ts";
import { READING_LISTS } from "../seo-reading-lists.ts";
import { ALL_SEO_PAGES, handleSeoContentRoute } from "../seo-pages.ts";

const VOID_HTML_TAGS = new Set(["meta", "br", "hr", "img", "link", "input"]);

function assertBalancedHtmlTags(label, html) {
  const withoutStyleOrScript = html
    .replace(/<style>[\s\S]*?<\/style>/g, "")
    .replace(/<script\b[^>]*>[\s\S]*?<\/script>/g, "");
  const stack = [];
  for (const match of withoutStyleOrScript.matchAll(/<\/?([a-zA-Z0-9]+)\b[^>]*>/g)) {
    const token = match[0];
    const tag = match[1].toLowerCase();
    if (VOID_HTML_TAGS.has(tag) || token.endsWith("/>")) continue;
    if (token.startsWith("</")) {
      const opened = stack.pop();
      assert.equal(opened, tag, `${label}: mismatched closing tag </${tag}> (expected </${opened}>)`);
    } else {
      stack.push(tag);
    }
  }
  assert.deepEqual(stack, [], `${label}: unclosed HTML tags: ${stack.join(", ")}`);
}

const SAMPLE_PAGES = [
  {
    path: "/guides",
    lang: "en",
    title: "ReaderPod Guides and Comparisons",
    metaDescription: "Explore practical guides for offline reading, bilingual translation, and AI audio on iPhone and iPad.",
    eyebrow: "Guides",
    h1: "ReaderPod Guides and Comparisons",
    lead: "Practical guides to getting more from your reading library on iPhone and iPad.",
    lastModified: "2026-12-23",
    ogType: "website",
    schemaType: "CollectionPage",
    breadcrumbs: [
      { name: "Home", path: "/" },
      { name: "Guides", path: "/guides" },
    ],
    alternates: [
      { hreflang: "en", href: "https://getreaderpod.app/guides" },
      { hreflang: "x-default", href: "https://getreaderpod.app/guides" },
    ],
    bodyHtml: "<h2>Start Here</h2><p>Browse guides on bilingual reading, audio narration, and RSS feeds.</p>",
    relatedPaths: ["/bilingual-reading"],
  },
  {
    path: "/bilingual-reading",
    lang: "en",
    title: "Bilingual Reading on iPhone and iPad",
    metaDescription: "Read long-form web articles and newsletters side by side in English and Chinese with ReaderPod.",
    eyebrow: "Bilingual Reading",
    h1: "Bilingual Reading on iPhone and iPad: Read Articles Side by Side",
    lead: "Turn any saved web article or newsletter into a paragraph-by-paragraph bilingual read.",
    lastModified: "2026-12-24",
    ogType: "article",
    schemaType: "Article",
    firstPublished: "2026-12-23",
    breadcrumbs: [
      { name: "Home", path: "/" },
      { name: "Guides", path: "/guides" },
      { name: "Bilingual Reading", path: "/bilingual-reading" },
    ],
    alternates: [
      { hreflang: "en", href: "https://getreaderpod.app/bilingual-reading" },
      { hreflang: "zh-Hans", href: "https://getreaderpod.app/zh/bilingual-reading" },
      { hreflang: "x-default", href: "https://getreaderpod.app/bilingual-reading" },
    ],
    bodyHtml: `<h2>How Side-by-Side Translation Works</h2>
<p>Open any saved article in Queue and toggle bilingual view.</p>
<div class="callout"><p>Re-opening an already-translated article never double-counts your monthly quota.</p></div>
<table><thead><tr><th>Plan</th><th>Translations/Month</th></tr></thead><tbody><tr><td>Free</td><td>15</td></tr><tr><td>Plus</td><td>150</td></tr><tr><td>Pro</td><td>500</td></tr></tbody></table>`,
    quickAnswers: [
      {
        question: "How many articles can I translate on the Free plan?",
        answer: "Free includes 15 unique bilingual article translations per month.",
      },
      {
        question: "Does re-opening a translated article use another credit?",
        answer: "No. Re-opening an already-translated article never double-counts.",
      },
    ],
    relatedPaths: ["/guides", "/zh/bilingual-reading"],
  },
  {
    path: "/zh/bilingual-reading",
    lang: "zh-Hans",
    title: "iPhone 与 iPad 英文文章双语对照阅读指南",
    metaDescription: "使用 ReaderPod 在 iPhone 和 iPad 上离线进行英文长文逐段双语对照阅读与听书。",
    eyebrow: "双语阅读",
    h1: "iPhone 与 iPad 英文文章双语对照阅读指南",
    lead: "把英文外刊、技术博客与 Newsletter 存进 ReaderPod，随时切换逐段双语对照。",
    lastModified: "2026-12-23",
    schemaType: "WebPage",
    breadcrumbs: [
      { name: "中文首页", path: "/zh" },
      { name: "双语阅读指南", path: "/zh/bilingual-reading" },
    ],
    alternates: [
      { hreflang: "en", href: "/bilingual-reading" },
      { hreflang: "zh-Hans", href: "/zh/bilingual-reading" },
      { hreflang: "x-default", href: "/bilingual-reading" },
    ],
    bodyHtml: "<h2>逐段对照体验</h2><p>在阅读器中一键开启中英双语对照，支持离线再次打开。</p>",
    quickAnswers: [
      {
        question: "免费版每月可以翻译多少篇文章？",
        answer: "免费版每月包含 15 篇双语对照翻译，重复打开已翻译文章不重复计次。",
      },
    ],
  },
];

test("/robots.txt allows search and AI crawlers, blocks /v1/ and /admin/, and advertises sitemap-index.xml", async () => {
  const res = handleRobotsTxt();
  assert.equal(res.status, 200);
  assert.equal(res.headers.get("content-type"), "text/plain; charset=utf-8");
  assert.equal(res.headers.get("cache-control"), "public, max-age=300");

  const body = await res.text();
  assert.match(body, /^User-agent: \*\nAllow: \/\nDisallow: \/v1\/\nDisallow: \/admin\//);
  for (const bot of [
    "Googlebot",
    "Bingbot",
    "Applebot",
    "OAI-SearchBot",
    "GPTBot",
    "ChatGPT-User",
    "Claude-SearchBot",
    "ClaudeBot",
    "Claude-User",
    "PerplexityBot",
    "Twitterbot",
    "facebookexternalhit",
  ]) {
    assert.match(body, new RegExp(`User-agent: ${bot}\\nAllow: /`));
  }
  assert.match(body, /Sitemap: https:\/\/getreaderpod\.app\/sitemap-index\.xml/);
});

test("/sitemap.xml 301-redirects to /sitemap-index.xml and /sitemap-index.xml is valid XML", async () => {
  const redirect = handleSitemapRedirect();
  assert.equal(redirect.status, 301);
  assert.equal(redirect.headers.get("location"), "https://getreaderpod.app/sitemap-index.xml");

  const indexRes = handleSitemapIndex(SAMPLE_PAGES);
  assert.equal(indexRes.status, 200);
  assert.equal(indexRes.headers.get("content-type"), "application/xml; charset=utf-8");
  const xml = await indexRes.text();
  assert.equal(XMLValidator.validate(xml), true);

  const parser = new XMLParser({ ignoreAttributes: false });
  const parsed = parser.parse(xml);
  assert.equal(parsed.sitemapindex.sitemap.loc, "https://getreaderpod.app/sitemap-0.xml");
  assert.equal(parsed.sitemapindex.sitemap.lastmod, "2026-12-24");
});

test("/sitemap-0.xml is valid XML with xhtml hreflang links, deduplication, and deterministic sorting", async () => {
  const duplicatedAndUnsorted = [SAMPLE_PAGES[2], SAMPLE_PAGES[0], SAMPLE_PAGES[1], SAMPLE_PAGES[1]];
  const res1 = handleSitemapUrls(duplicatedAndUnsorted);
  const res2 = handleSitemapUrls(SAMPLE_PAGES);
  assert.equal(res1.status, 200);
  assert.equal(res1.headers.get("content-type"), "application/xml; charset=utf-8");

  const xml1 = await res1.text();
  const xml2 = await res2.text();
  assert.equal(xml1, xml2, "sitemap-0.xml output must be deterministic and deduplicated");
  assert.equal(XMLValidator.validate(xml1), true);
  assert.match(xml1, /xmlns:xhtml="http:\/\/www\.w3\.org\/1999\/xhtml"/);

  const parser = new XMLParser({ ignoreAttributes: false, attributeNamePrefix: "@_" });
  const parsed = parser.parse(xml1);
  const urls = parsed.urlset.url;
  assert.ok(Array.isArray(urls));

  const locs = urls.map((u) => u.loc);
  assert.equal(locs[0], "https://getreaderpod.app/");
  assert.equal(new Set(locs).size, locs.length, "sitemap URLs must be deduplicated");
  assert.deepEqual(locs, [
    "https://getreaderpod.app/",
    "https://getreaderpod.app/bilingual-reading",
    "https://getreaderpod.app/guides",
    "https://getreaderpod.app/privacy",
    "https://getreaderpod.app/support",
    "https://getreaderpod.app/terms",
    "https://getreaderpod.app/zh/bilingual-reading",
  ]);

  const homeEntry = urls[0];
  assert.equal(homeEntry.lastmod, "2026-12-31", "Child updates must not change the actual homepage modification date");
  const homeAlternates = homeEntry["xhtml:link"].map((l) => [l["@_hreflang"], l["@_href"]]);
  assert.deepEqual(homeAlternates, [
    ["en", "https://getreaderpod.app/"],
    ["zh-Hans", "https://getreaderpod.app/zh"],
    ["x-default", "https://getreaderpod.app/"],
  ]);

  const zhEntry = urls.find((u) => u.loc === "https://getreaderpod.app/zh/bilingual-reading");
  assert.equal(zhEntry.lastmod, "2026-12-23");
  const zhAlts = zhEntry["xhtml:link"].map((l) => [l["@_hreflang"], l["@_href"]]);
  assert.deepEqual(zhAlts, [
    ["en", "https://getreaderpod.app/bilingual-reading"],
    ["zh-Hans", "https://getreaderpod.app/zh/bilingual-reading"],
    ["x-default", "https://getreaderpod.app/bilingual-reading"],
  ]);
});

test("/llms.txt and /llms-full.txt are factual, grounded in product-marketing.md, and zero-slop", async () => {
  const llmsRes = handleLlmsTxt(SAMPLE_PAGES);
  assert.equal(llmsRes.status, 200);
  assert.equal(llmsRes.headers.get("content-type"), "text/markdown; charset=utf-8");
  const llmsText = await llmsRes.text();
  assert.match(llmsText, /^# ReaderPod/m);
  assert.match(llmsText, /https:\/\/getreaderpod\.app\/guides/);
  assert.match(llmsText, /https:\/\/getreaderpod\.app\/bilingual-reading/);
  assert.match(llmsText, /https:\/\/getreaderpod\.app\/listen-to-articles/);
  assert.match(llmsText, /https:\/\/getreaderpod\.app\/alternatives\/pocket/);
  assert.match(llmsText, /https:\/\/getreaderpod\.app\/zh/);
  assert.match(llmsText, /https:\/\/getreaderpod\.app\/llms-full\.txt/);
  assert.match(llmsText, /https:\/\/getreaderpod\.app\/sitemap-index\.xml/);
  assert.match(llmsText, /https:\/\/getreaderpod\.app\/robots\.txt/);
  assert.doesNotMatch(llmsText, /—/, "/llms.txt must not contain em-dashes");

  const fullRes = handleLlmsFullTxt();
  assert.equal(fullRes.status, 200);
  assert.equal(fullRes.headers.get("content-type"), "text/markdown; charset=utf-8");
  const fullText = await fullRes.text();

  // Factual grounding checks
  assert.match(fullText, /Aspectly Labs/);
  assert.match(fullText, /6844244508/);
  assert.match(fullText, /\bDiscover\b[\s\S]*\bFeeds\b[\s\S]*\bQueue\b[\s\S]*\bSearch\b/);
  assert.match(fullText, /\bNotebook\b/);
  assert.match(fullText, /\bArchive\b/);
  assert.match(fullText, /\bFolio\b/);
  for (const locale of ["en", "zh-Hans", "zh-Hant", "fr", "ja", "es", "ko"]) {
    assert.match(fullText, new RegExp(`\`${locale}\``));
  }
  assert.match(fullText, /\$0/);
  assert.match(fullText, /\$9\.99\/mo/);
  assert.match(fullText, /\$83\.99\/yr/);
  assert.match(fullText, /\$19\.99\/mo/);
  assert.match(fullText, /\$143\.99\/yr/);
  assert.match(fullText, /Up to 50/);
  assert.match(fullText, /Up to 500/);
  assert.match(fullText, /Up to 2,000/);
  assert.match(fullText, /15\/month/);
  assert.match(fullText, /150\/month/);
  assert.match(fullText, /500\/month/);
  assert.match(fullText, /30\/month/);
  assert.match(fullText, /200\/month/);
  assert.match(fullText, /600\/month/);
  assert.match(fullText, /5\/day/);
  assert.match(fullText, /5 hours\/month/);
  assert.match(fullText, /7-day complimentary trial/);
  assert.match(fullText, /Zone A/);
  assert.match(fullText, /Zone B/);
  assert.match(fullText, /Zone C/);
  assert.match(fullText, /founder@getreaderpod\.app/);
  assert.match(fullText, /support@getreaderpod\.app/);
  assert.match(fullText, /privacy@getreaderpod\.app/);
  assert.match(fullText, /legal@getreaderpod\.app/);

  // Zero slop and zero banned internal engineering jargon
  assert.doesNotMatch(fullText, /—/, "/llms-full.txt must not contain em-dashes");
  for (const banned of [
    /\bREST API\b/i,
    /\bAPI Token\b/i,
    /\bTextKit 2\b/i,
    /\bGRDB\b/,
    /\bCloudflare R2\b/i,
    /\bDefuddle\b/i,
    /\bRSSHub\b/i,
    /\bStoreKit 2\b/i,
    /\bClerk\b/,
    /\bRevenueCat\b/,
    /\bPostHog\b/,
    /\bSwiftUI\b/,
    /\bAVQueuePlayer\b/,
    /\bcrafted\b/i,
    /\belevate\b/i,
    /\bzero clutter\b/i,
    /\bunlock your potential\b/i,
    /\breimagine\b/i,
    /\bsupercharge\b/i,
    /\beffortlessly\b/i,
    /\bseamlessly\b/i,
  ]) {
    assert.doesNotMatch(fullText, banned, `/llms-full.txt must not match banned pattern ${banned}`);
  }
});

test("enrichHomepageHtml injects SoftwareApplication + Organization JSON-LD and hreflang idempotently", () => {
  const original = `<!doctype html>
<html lang="en">
<head>
  <meta charset="utf-8" />
  <title>ReaderPod</title>
  <script type="application/ld+json">{"@context":"https://schema.org","@type":"WebSite","name":"ReaderPod"}</script>
</head>
<body><main>Hello Ploy</main><script src="/_p/script.js"></script></body>
</html>`;

  const enrichedOnce = enrichHomepageHtml(original);
  const enrichedTwice = enrichHomepageHtml(enrichedOnce);
  assert.equal(enrichedTwice, enrichedOnce, "enrichHomepageHtml must be strictly idempotent");

  // Preserves existing Ploy markup and scripts verbatim
  assert.ok(enrichedOnce.includes('<script type="application/ld+json">{"@context":"https://schema.org","@type":"WebSite","name":"ReaderPod"}</script>'));
  assert.ok(enrichedOnce.includes('<script src="/_p/script.js"></script>'));

  // Injects bidirectional hreflang tags before </head>
  const head = enrichedOnce.match(/<head>[\s\S]*?<\/head>/i)?.[0] ?? "";
  assert.ok(head.includes('<link rel="alternate" hreflang="en" href="https://getreaderpod.app/" />'));
  assert.ok(head.includes('<link rel="alternate" hreflang="zh-Hans" href="https://getreaderpod.app/zh" />'));
  assert.ok(head.includes('<link rel="alternate" hreflang="x-default" href="https://getreaderpod.app/" />'));

  // Validates injected JSON-LD @graph
  const jsonLdMatch = head.match(/<script id="readerpod-seo-jsonld" type="application\/ld\+json">([\s\S]*?)<\/script>/);
  assert.ok(jsonLdMatch, "expected injected readerpod-seo-jsonld script tag");
  const parsed = JSON.parse(jsonLdMatch[1]);
  assert.equal(parsed["@context"], "https://schema.org");
  assert.ok(Array.isArray(parsed["@graph"]));

  const org = parsed["@graph"].find((n) => n["@type"] === "Organization");
  assert.equal(org.name, "ReaderPod");
  assert.equal(org.legalName, "Aspectly Labs");
  assert.deepEqual(org.sameAs, [APP_STORE_URL, PRODUCT_HUNT_URL]);
  assert.deepEqual(org.sameAs, [...ORGANIZATION_SAME_AS]);
  // Product Hunt stays strictly in JSON-LD sameAs — never rendered as visible markup
  const bodyOnly = enrichedOnce.replace(/<head>[\s\S]*?<\/head>/i, "");
  assert.doesNotMatch(bodyOnly, /producthunt/i);

  const app = parsed["@graph"].find((n) => n["@type"] === "SoftwareApplication");
  assert.equal(app.name, "ReaderPod");
  assert.equal(app.applicationCategory, "NewsApplication");
  assert.equal(app.operatingSystem, "iOS, iPadOS");
  assert.equal(app.downloadUrl, APP_STORE_URL);
  assert.equal(app.installUrl, APP_STORE_URL);
  assert.equal(app.aggregateRating, undefined, "must not fabricate AggregateRating");
  assert.deepEqual(app.offers, [{
    "@type": "Offer",
    name: "ReaderPod free download",
    price: "0",
    priceCurrency: "USD",
    availability: "https://schema.org/InStock",
    url: APP_STORE_URL,
  }]);

  // Does not duplicate an already-present hreflang link
  const withExistingEn = `<html><head><link rel="alternate" hreflang="en" href="https://getreaderpod.app/" /></head><body></body></html>`;
  const enrichedExisting = enrichHomepageHtml(withExistingEn);
  assert.equal([...enrichedExisting.matchAll(/hreflang="en"/g)].length, 1);

  // Safe no-op when </head> is absent
  assert.equal(enrichHomepageHtml("<div>fragment</div>"), "<div>fragment</div>");

  // Injects Web App CTA bar before <astro-island> and SEO directory after </astro-island>
  // without mutating inside the Astro/React island, linking every canonical SEO/GEO route + Web App.
  const astroHome = `<!doctype html><html lang="en"><head><title>ReaderPod</title></head><body><astro-island uid="abc"><main>Hero</main></astro-island></body></html>`;
  const enrichedAstro = enrichHomepageHtml(astroHome);
  assert.equal(enrichHomepageHtml(enrichedAstro), enrichedAstro, "astro homepage enrichment must be idempotent");
  assertBalancedHtmlTags("enriched-astro-homepage", enrichedAstro);
  assert.ok(enrichedAstro.includes('<astro-island uid="abc"><main>Hero</main></astro-island>'), "must never mutate inside astro-island");
  assert.ok(enrichedAstro.indexOf('id="readerpod-web-bar"') < enrichedAstro.indexOf("<astro-island"));
  assert.ok(enrichedAstro.indexOf('id="readerpod-seo-links"') > enrichedAstro.indexOf("</astro-island>"));
  assert.ok(enrichedAstro.includes('class="rp-bar-cta" href="https://app.getreaderpod.app?rp_entry=home"'));
  assert.doesNotMatch(enrichedAstro.replace(/<head>[\s\S]*?<\/head>/i, ""), /producthunt/i);
  for (const page of ALL_SEO_PAGES) {
    assert.ok(
      enrichedAstro.includes(`href="${page.path}"`),
      `enriched homepage must link directly to ${page.path} at crawl depth 1`
    );
  }
});

test("renderSeoPage produces valid HTML5, JSON-LD @graph without deprecated types, and all required links", async () => {
  for (const entry of SAMPLE_PAGES) {
    const res = renderSeoPage(entry, SAMPLE_PAGES);
    assert.equal(res.status, 200);
    assert.equal(res.headers.get("content-type"), "text/html; charset=utf-8");
    assert.equal(res.headers.get("cache-control"), "public, max-age=300");

    const html = await res.text();
    assert.ok(html.startsWith("<!doctype html>"));
    assert.ok(html.includes(`<html lang="${entry.lang}">`));
    assert.ok(html.includes('<meta name="robots" content="index, follow" />'));
    assert.ok(html.includes(`<link rel="canonical" href="https://getreaderpod.app${entry.path}" />`));
    assert.ok(html.includes('content="https://getreaderpod.app/readerpod-share.jpg"'));
    assert.ok(html.includes(`href="${APP_STORE_URL}"`));
    assert.ok(html.includes('href="https://app.getreaderpod.app"'));
    assert.doesNotMatch(html, /—/, `${entry.path} layout must not inject em-dashes`);
    assertBalancedHtmlTags(entry.path, html);

    // Footer nav contains all required paths for the actual locale.
    const footer = html.match(/<footer\b[^>]*>[\s\S]*?<\/footer>/)?.[0];
    assert.ok(footer, entry.path);
    const guidePaths = entry.lang === "zh-Hans"
      ? ["/zh/save-articles-iphone", "/zh/bilingual-reading", "/zh/listen-to-articles", "/zh/rss-newsletter-reader-iphone", "/zh/pocket-alternative"]
      : ["/guides/save-articles-iphone", "/guides/rss-newsletter-reader-iphone", "/bilingual-reading", "/listen-to-articles", "/alternatives/pocket"];
    for (const navPath of ["/", "/guides", "/zh", "/privacy", "/terms", "/support", ...guidePaths]) {
      assert.ok(footer.includes(`href="${navPath}"`), `${entry.path} footer must link to ${navPath}`);
    }

    // Valid JSON-LD @graph
    const jsonLdMatch = html.match(/<script type="application\/ld\+json">([\s\S]*?)<\/script>/);
    assert.ok(jsonLdMatch, `${entry.path} must include JSON-LD script`);
    const graphDoc = JSON.parse(jsonLdMatch[1]);
    assert.equal(graphDoc["@context"], "https://schema.org");
    const graph = graphDoc["@graph"];
    assert.ok(Array.isArray(graph));

    const types = graph.map((node) => node["@type"]);
    assert.ok(types.includes("Organization"));
    assert.ok(types.includes("WebSite"));
    assert.ok(types.includes("BreadcrumbList"));
    assert.ok(types.includes(entry.schemaType));
    assert.ok(types.includes("SoftwareApplication"));
    assert.ok(!types.includes("FAQPage"), "must not emit deprecated FAQPage schema");
    assert.ok(!types.includes("HowTo"), "must not emit deprecated HowTo schema");

    const org = graph.find((n) => n["@type"] === "Organization");
    assert.equal(org.name, "ReaderPod");
    assert.equal(org.legalName, "Aspectly Labs");
    assert.equal(org.url, "https://getreaderpod.app");
    assert.equal(org.logo, "https://getreaderpod.app/readerpod-icon.png");
    assert.deepEqual(org.sameAs, [APP_STORE_URL, PRODUCT_HUNT_URL]);
    const bodyWithoutHead = html.replace(/<head>[\s\S]*?<\/head>/i, "");
    assert.doesNotMatch(bodyWithoutHead, /producthunt/i, `${entry.path} must not render visible Product Hunt badge`);

    const app = graph.find((n) => n["@type"] === "SoftwareApplication");
    assert.equal(app.aggregateRating, undefined);
    assert.deepEqual(app.offers, [{
      "@type": "Offer",
      name: "ReaderPod free download",
      price: "0",
      priceCurrency: "USD",
      availability: "https://schema.org/InStock",
      url: APP_STORE_URL,
    }]);

    if (entry.schemaType === "Article") {
      const article = graph.find((n) => n["@type"] === "Article");
      assert.equal(article.headline, entry.h1);
      assert.equal(article.datePublished, entry.firstPublished);
      assert.equal(article.dateModified, entry.lastModified);
      assert.equal(article.inLanguage, entry.lang);
      assert.ok(article.author);
      assert.ok(article.publisher);
      assert.equal(article.image, "https://getreaderpod.app/readerpod-share.jpg");
      assert.equal(article.mainEntityOfPage["@id"], `https://getreaderpod.app${entry.path}`);
    }

    if (entry.quickAnswers && entry.quickAnswers.length > 0) {
      assert.match(html, /<section class="quick-answers"/);
      for (const qa of entry.quickAnswers) {
        assert.ok(html.includes(`<h3>${qa.question}</h3>`));
      }
    }
  }
});

test("handleSeoContentRoute supports trailing-slash normalization and returns null for unknown paths", async () => {
  assert.equal(ALL_SEO_PAGES.length, 17 + 1 + READING_LISTS.length);
  const res = handleSeoContentRoute("/bilingual-reading/", SAMPLE_PAGES);
  assert.ok(res instanceof Response);
  assert.equal(res.status, 200);
  assert.match(await res.text(), /Bilingual Reading on iPhone and iPad/);
  assert.equal(handleSeoContentRoute("/does-not-exist", SAMPLE_PAGES), null);
  assert.equal(handleSeoMetaRoute("/does-not-exist"), null);
});

test("integrated ALL_SEO_PAGES registry renders every page and populates each canonical sitemap URL", async () => {
  const paths = ALL_SEO_PAGES.map((p) => p.path);
  assert.equal(new Set(paths).size, ALL_SEO_PAGES.length, "All SEO pages must have unique paths");

  // Sitemap-0 must contain homepage + 3 legal/support + every registered SEO page.
  const sitemapRes = handleSitemapUrls();
  assert.equal(sitemapRes.status, 200);
  const xml = await sitemapRes.text();
  assert.equal(XMLValidator.validate(xml), true, "Integrated sitemap-0.xml must be valid XML");
  const locs = [...xml.matchAll(/<loc>([^<]+)<\/loc>/g)].map((m) => m[1]);
  const records = new XMLParser().parse(xml).urlset.url;
  const updatedPaths = ["/guides", "/alternatives/pocket", "/alternatives/omnivore", "/compare/readwise-reader", "/compare/matter", "/bilingual-reading", "/listen-to-articles", "/guides/rss-newsletter-reader-iphone", "/guides/ai-reading-assistant-folio", "/zh", "/zh/bilingual-reading", "/zh/listen-to-articles", "/zh/pocket-alternative", "/guides/save-articles-iphone", "/zh/save-articles-iphone", "/zh/rss-newsletter-reader-iphone", "/guides/free-read-it-later-app-iphone"];
  const newPaths = ["/guides/save-articles-iphone", "/zh/save-articles-iphone", "/zh/rss-newsletter-reader-iphone", "/guides/free-read-it-later-app-iphone"];
  assert.equal(records.find(record => record.loc === "https://getreaderpod.app/").lastmod, "2026-12-31");
  for (const path of ["/privacy", "/terms", "/support"]) {
    assert.equal(records.find(record => record.loc === `https://getreaderpod.app${path}`).lastmod, path === "/privacy" ? "2026-12-22" : "2026-12-31");
  }
  assert.equal(locs.length, ALL_SEO_PAGES.length + 4, `Expected every canonical URL in sitemap-0.xml, got ${locs.length}`);
  assert.equal(locs[0], "https://getreaderpod.app/");
  for (const path of ["/guides/save-articles-iphone", "/zh/save-articles-iphone"]) {
    const absolute = `https://getreaderpod.app${path}`;
    const row = [...xml.matchAll(/<url>[\s\S]*?<\/url>/g)].map((m) => m[0])
      .find((item) => item.includes(`<loc>${absolute}</loc>`));
    assert.ok(row, `missing new save guide ${path}`);
    assert.match(row, /<lastmod>2026-12-31<\/lastmod>/);
    assert.match(row, /hreflang="en" href="https:\/\/getreaderpod\.app\/guides\/save-articles-iphone"/);
    assert.match(row, /hreflang="zh-Hans" href="https:\/\/getreaderpod\.app\/zh\/save-articles-iphone"/);
    assert.match(row, /hreflang="x-default" href="https:\/\/getreaderpod\.app\/guides\/save-articles-iphone"/);
  }

  for (const path of ["/guides/rss-newsletter-reader-iphone", "/zh/rss-newsletter-reader-iphone"]) {
    const row = [...xml.matchAll(/<url>[\s\S]*?<\/url>/g)].map((m) => m[0])
      .find((item) => item.includes(`<loc>https://getreaderpod.app${path}</loc>`));
    assert.ok(row, `missing RSS guide ${path}`);
    assert.match(row, /<lastmod>2026-12-31<\/lastmod>/);
    assert.match(row, /hreflang="en" href="https:\/\/getreaderpod\.app\/guides\/rss-newsletter-reader-iphone"/);
    assert.match(row, /hreflang="zh-Hans" href="https:\/\/getreaderpod\.app\/zh\/rss-newsletter-reader-iphone"/);
    assert.match(row, /hreflang="x-default" href="https:\/\/getreaderpod\.app\/guides\/rss-newsletter-reader-iphone"/);
  }

  for (const entry of ALL_SEO_PAGES) {
    assert.ok(locs.includes(`https://getreaderpod.app${entry.path}`), `sitemap-0.xml missing ${entry.path}`);
    const res = handleSeoContentRoute(entry.path);
    assert.ok(res instanceof Response, `Expected Response for ${entry.path}`);
    assert.equal(res.status, 200);
    const html = await res.text();
    assert.ok(html.includes(`<html lang="${entry.lang}">`), `${entry.path} lang attribute mismatch`);
    assert.ok(html.includes(`<link rel="canonical" href="https://getreaderpod.app${entry.path}" />`));
    const ldMatch = html.match(/<script type="application\/ld\+json">([\s\S]*?)<\/script>/);
    assert.ok(ldMatch, `${entry.path} missing JSON-LD`);
    const parsed = JSON.parse(ldMatch[1]);
    const graph = parsed["@graph"];
    assert.ok(Array.isArray(graph));
    const expectedLastmod = entry.path === "/reading-lists" || entry.path.startsWith("/reading-lists/")
      ? entry.lastModified
      : updatedPaths.includes(entry.path) ? "2026-12-31" : "2026-12-23";
    const record = records.find(record => record.loc === `https://getreaderpod.app${entry.path}`);
    assert.equal(record.lastmod, expectedLastmod, `${entry.path}: sitemap freshness`);
    const pageNode = graph.find(node => node["@type"] === entry.schemaType);
    assert.equal(pageNode.dateModified, expectedLastmod, `${entry.path}: structured modification date`);
    assert.equal(pageNode.datePublished, entry.schemaType === "Article" ? (newPaths.includes(entry.path) ? "2026-12-31" : "2026-12-23") : undefined);
    assert.ok(html.includes(`<time datetime="${expectedLastmod}">${expectedLastmod}</time>`), `${entry.path}: visible modification date`);
    const org = graph.find((n) => n["@type"] === "Organization");
    assert.deepEqual(org.sameAs, [APP_STORE_URL, PRODUCT_HUNT_URL]);
    const bodyOnly = html.replace(/<head>[\s\S]*?<\/head>/i, "");
    assert.doesNotMatch(bodyOnly, /producthunt/i, `${entry.path} must not render visible Product Hunt badge`);
    // Ensure relatedPaths resolve cleanly to existing pages
    for (const rel of entry.relatedPaths || []) {
      assert.ok(paths.includes(rel), `${entry.path} has dangling relatedPath ${rel}`);
    }
  }
});

test("legal-pages.ts includes Organization sameAs (App Store + Product Hunt, JSON-LD only) and /guides + /zh footer links", async () => {
  for (const path of ["/privacy", "/terms", "/support"]) {
    const res = handlePublicSiteRoute(path);
    assert.ok(res);
    const html = await res.text();
    const schema = JSON.parse(html.match(/<script type="application\/ld\+json">([\s\S]*?)<\/script>/)[1]);
    assert.deepEqual(schema.publisher.sameAs, [APP_STORE_URL, PRODUCT_HUNT_URL]);
    const bodyOnly = html.replace(/<head>[\s\S]*?<\/head>/i, "");
    assert.doesNotMatch(bodyOnly, /producthunt/i);
    assert.ok(html.includes('<a href="/guides">Guides</a>'));
    assert.ok(html.includes('<a href="/zh">中文</a>'));
  }
});

test("public plan and portability facts agree across rendered pages, FAQ, legal terms and llms", async () => {
  function row(html, label) {
    const cells = [...html.matchAll(/<tr>([\s\S]*?)<\/tr>/g)]
      .map(m => [...m[1].matchAll(/<td>([\s\S]*?)<\/td>/g)].map(c => c[1]))
      .find(c => c[0] === label);
    assert.ok(cells, label);
    return cells.slice(1);
  }
  const en = await handleSeoContentRoute("/guides").text();
  assert.deepEqual(row(en, "RSS feeds &amp; Following"), ["Up to 50", "Up to 500", "Up to 2,000"]);
  assert.deepEqual(row(en, "Bilingual translations (per unique article)"), ["Up to 15/month", "Up to 150/month", "Up to 500/month"]);
  assert.deepEqual(row(en, "Folio AI reading assistant queries"), ["Up to 30/month", "Up to 200/month", "Up to 600/month"]);
  assert.deepEqual(row(en, "Newsletter forwarding &amp; Gmail sync"), ["Not included", "Forwarding included; Gmail only where available", "Forwarding included; Gmail only where available"]);
  assert.equal(row(en, "AI voice narration")[0], "Not included");
  assert.match(en, /separate daily and monthly AI usage allowances/);
  assert.match(en, /website checkout where available/);

  const zh = await handleSeoContentRoute("/zh").text();
  assert.deepEqual(row(zh, "Newsletter 邮箱转发与 Gmail 同步"), ["不含", "含转发；Gmail 同步仅在功能可用时", "含转发；Gmail 同步仅在功能可用时"]);
  assert.match(zh, /只有主动订阅 Plus 或 Pro 才会收费/);
  assert.match(zh, /或在支持网页结账的地区通过网站订阅/);
  assert.match(zh, /另受每日及每月共享 AI 用量限制/);
  assert.match(zh, /privacy@getreaderpod\.app/);
  assert.match(zh, /设备端 Markdown 或 JSON 导出仅在功能开启时提供/);

  for (const path of ["/alternatives/pocket", "/zh/pocket-alternative"]) {
    const page = await handleSeoContentRoute(path).text();
    assert.ok(page.includes('href="https://support.mozilla.org/en-US/kb/future-of-pocket"'));
    assert.match(page, /November 12, 2025|2025 年 11 月 12 日/);
    assert.match(page, /CSV or HTML|CSV 或 HTML/);
    assert.match(page, /can no longer download one from Pocket|无法再从 Pocket 下载数据/);
    assert.match(page, /privacy@getreaderpod\.app/);
    assert.doesNotMatch(page, /随时将个人书库.*导出为 Markdown 或 JSON|or export your library, highlights, and notes in Markdown or JSON/);
  }

  const rss = await handleSeoContentRoute("/guides/rss-newsletter-reader-iphone").text();
  const newsletter = row(rss, "ReaderPod Plus");
  // Selection is by first cell (plan name); the forwarding cell is kept distinct from current RSS limits.
  assert.match(newsletter[2], /@mail\.getreaderpod\.app.*Gmail sync where available/);
  assert.match(rss, /Otherwise use your personal forwarding address/);
  assert.match(rss, /Google sign-in alone does not connect Gmail/);

  const listening = await handleSeoContentRoute("/listen-to-articles").text();
  assert.ok(listening.includes('href="https://support.apple.com/guide/iphone/listen-to-a-webpage-iph449fc616c/ios"'));
  assert.match(listening, /without a ReaderPod subscription/);
  assert.match(listening, /may happen before five hours of Frontier narration/);

  const llms = await handleLlmsFullTxt().text();
  assert.match(llms, /\| Standard AI voices \(read-along narration\) \| Not included \| Unlimited \| Unlimited \|/);
  assert.match(llms, /\| Bilingual translations \(per unique article\) \| Up to 15\/month \| Up to 150\/month \| Up to 500\/month \|/);
  assert.match(llms, /separate daily and monthly shared AI usage limits/);
  assert.match(llms, /Forwarding included; Gmail sync where available/);
  assert.match(llms, /library copy at privacy@getreaderpod\.app/);
  assert.match(llms, /Markdown or JSON export is only available when enabled/);

  const terms = await handlePublicSiteRoute("/terms").text();
  assert.match(terms, /Standard and Frontier AI voices, newsletter forwarding, Gmail sync, and Discover editorial picks are not included on Free/);
  assert.match(terms, /subject to separate daily and monthly AI usage allowances/);
  assert.match(terms, /website checkout where available/);
  assert.match(terms, /Gmail sync where available and separately authorized/);
});

test("each actual CTA and standalone quota table advertises eligibility and ceilings, not unconditional entitlements", async () => {
  const { ALL_SEO_PAGES } = await import("../seo-pages.ts");
  for (const entry of ALL_SEO_PAGES) {
    const html = await handleSeoContentRoute(entry.path).text();
    const cta = html.match(/<section class="cta-box"[^>]*>[\s\S]*?<p>([\s\S]*?)<\/p>/)?.[1];
    assert.ok(cta, entry.path);
    if (entry.lang === "zh-Hans") {
      if (/7\s*天/.test(cta)) assert.match(cta, /符合条件的新账号/, entry.path);
    } else {
      if (/7-day/.test(cta)) assert.match(cta, /eligible new accounts/i, entry.path);
    }
  }
  const readwise = await handleSeoContentRoute("/compare/readwise-reader").text();
  const matter = await handleSeoContentRoute("/compare/matter").text();
  for (const html of [readwise, matter]) {
    const readerpodPlanCell = [...html.matchAll(/<td>(Free \(\$0\)[\s\S]*?)<\/td>/g)]
      .map(m => m[1]).find(cell => /7-day/.test(cell));
    assert.match(readerpodPlanCell, /7-day (?:free )?trial for eligible new accounts/);
  }
  const faq = readwise.match(/<h3>[^<]*free[^<]*<\/h3>\s*<p>([\s\S]*?)<\/p>/i)?.[1];
  assert.match(faq, /7-day free trial for eligible new accounts/);
  for (const [path, amounts] of [
    ["/bilingual-reading", ["15", "150", "500"]],
    ["/guides/ai-reading-assistant-folio", ["15", "150", "500"]],
  ]) {
    const html = await handleSeoContentRoute(path).text();
    for (const amount of amounts) {
      assert.ok(html.includes(`<td>Up to ${amount} unique articles/month</td>`), path + ": " + amount);
    }
    assert.match(html.match(/<section class="cta-box"[^>]*>[\s\S]*?<p>([\s\S]*?)<\/p>/)?.[1],
      /up to (?:15|30).*subject to separate daily and monthly AI usage allowances/);
  }
});

test("saving guides preserve free saving and disclose optional reading plan limits in the actual feature paragraph", async () => {
  for (const [path, limit, voice] of [
    ["/guides/save-articles-iphone", /Translation is subject to plan limits and separate daily and monthly AI usage allowances/, /AI narration is available with an eligible paid plan or trial/],
    ["/zh/save-articles-iphone", /翻译受套餐上限及每日、每月独立 AI 用量限制/, /AI 语音朗读需符合条件的付费套餐或试用资格，不影响免费保存文章/],
  ]) {
    const html = await handleSeoContentRoute(path).text();
    const feature = [...html.matchAll(/<p>([\s\S]*?)<\/p>/g)].map(m => m[1])
      .find(p => p.includes('/bilingual-reading"') && p.includes('/listen-to-articles"'));
    assert.match(feature, limit, path);
    assert.match(feature, voice, path);
    const cta = html.match(/<section class="cta-box"[^>]*>[\s\S]*?<p>([\s\S]*?)<\/p>/)?.[1];
    assert.match(cta, /Free plan|免费的稍后阅读队列/, path);
    assert.doesNotMatch(cta, /trial|试用/, path);
  }
});

test("Chinese editorial footer uses localized reading-guide destinations instead of English-only replacements", async () => {
  for (const entry of ALL_SEO_PAGES.filter(page => page.lang === "zh-Hans")) {
    const html = await handleSeoContentRoute(entry.path).text();
    const footer = html.match(/<footer\b[^>]*>[\s\S]*?<\/footer>/)?.[0];
    assert.ok(footer, entry.path);
    for (const path of ["/zh", "/zh/bilingual-reading", "/zh/listen-to-articles", "/zh/pocket-alternative", "/zh/save-articles-iphone", "/zh/rss-newsletter-reader-iphone", "/privacy", "/terms", "/support"]) {
      assert.ok(footer.includes(`href="${path}"`), entry.path + ": missing localized destination " + path);
    }
    assert.doesNotMatch(footer, /href="\/(?:bilingual-reading|listen-to-articles|alternatives\/pocket|guides\/rss-newsletter-reader-iphone)"/);
  }
});

test("Chinese bilingual guide addresses the actual alternatives, task steps and offline limits", async () => {
  const html = await handleSeoContentRoute("/zh/bilingual-reading").text();
  const comparison = html.match(/<h2>[^<]*浏览器翻译[^<]*<\/h2>([\s\S]*?)<h2>/)?.[1];
  assert.ok(comparison);
  for (const source of [
    "https://support.apple.com/zh-cn/guide/iphone/iph1fbef4daa/27/ios/27",
    "https://apps.apple.com/cn/app/trancy-ai%E7%BF%BB%E8%AF%91-%E5%8F%8C%E8%AF%AD%E5%AD%97%E5%B9%95/id6475386403",
    "https://apps.apple.com/cn/app/clipora-%E7%A8%8D%E5%90%8E%E9%98%85%E8%AF%BB-%E8%AF%BB%E5%90%AC%E8%AE%B0%E5%A4%96%E8%AF%AD%E5%AD%A6%E4%B9%A0%E5%8A%A9%E6%89%8B/id6747252007",
  ]) assert.ok(comparison.includes(`href="${source}"`), source);
  assert.match(comparison, /页面菜单.*翻译成/);
  assert.match(comparison, /已经下载.*已经生成/);
  const modeStep = [...html.matchAll(/<li>([\s\S]*?)<\/li>/g)].map(match => match[1])
    .find(item => item.startsWith("<strong>按需切换双语视图</strong>"));
  assert.match(modeStep, /长按阅读器的翻译按钮.*显示模式（Display Mode）.*双语对照（Bilingual）/);
  assert.match(modeStep, /翻译为（Translate To）.*简体中文/);
  assert.match(modeStep, /原文（Original）.*双语对照（Bilingual）.*已翻译（Translated，纯译文）/);
  assert.match(html, /首次翻译需要联网/);
  const faq = html.match(/<h3>用 Safari 翻译网页和 ReaderPod 双语阅读有什么区别？<\/h3>\s*<p>([\s\S]*?)<\/p>/)?.[1];
  assert.match(faq, /联网下载正文并生成译文后，再离线精读/);
});

test("machine-readable product reference makes bounded saving and paid AI use explicit and points to the actual guides", async () => {
  const llms = await handleLlmsFullTxt().text();
  const promise = llms.split("\n").find(line => line.startsWith("- **Core Promise:**"));
  assert.match(promise, /eligible web links/);
  assert.match(promise, /downloaded article text/);
  assert.match(promise, /eligible paid plans or trial/);
  assert.doesNotMatch(promise, /save anything|whenever you want/i);
  assert.match(llms, /https:\/\/getreaderpod\.app\/guides\/save-articles-iphone/);
  assert.match(llms, /https:\/\/getreaderpod\.app\/zh\/bilingual-reading/);
});

test("Worker fallback homepage exposes an accurate task-oriented title, H1 and search description", async () => {
  const html = await handlePublicSiteRoute("/").text();
  const description = html.match(/<meta name="description" content="([^"]+)"/)?.[1];
  assert.match(description, /read-it-later.*iPhone and iPad/i);
  assert.match(description, /offline.*bilingual/i);
  assert.match(html, /<h1>Read later on iPhone and iPad<\/h1>/);
  assert.match(html, /<title>[^<]*reading library[^<]*<\/title>/i);
});

test("actual English and Chinese routes share the free app install offer without changing visible optional subscription prices", async () => {
  const homepage = enrichHomepageHtml('<html lang="en"><head><title>ReaderPod</title></head><body></body></html>');
  function apps(html) {
    return [...html.matchAll(/<script[^>]*type="application\/ld\+json"[^>]*>([\s\S]*?)<\/script>/g)]
      .flatMap(match => JSON.parse(match[1])["@graph"] || [])
      .filter(node => node["@type"] === "SoftwareApplication");
  }
  const [homepageApp] = apps(homepage);
  assert.equal(apps(enrichHomepageHtml(homepage)).length, 1);
  assert.equal(homepageApp.offers.length, 1);
  assert.equal(homepageApp.offers[0].price, "0");
  for (const path of ["/guides", "/zh", "/guides/save-articles-iphone", "/zh/save-articles-iphone"]) {
    const html = await handleSeoContentRoute(path).text();
    assert.deepEqual(apps(html), [homepageApp], path);
    if (path === "/guides" || path === "/zh") {
      const body = html.replace(/<head>[\s\S]*?<\/head>/i, "");
      for (const price of ["$9.99", "$83.99", "$19.99", "$143.99"]) {
        assert.ok(body.includes(price), path + ": missing visible optional plan price " + price);
      }
    }
  }
  for (const content of [await handleLlmsFullTxt().text(), await handlePublicSiteRoute("/terms").text()]) {
    for (const price of ["$9.99", "$83.99", "$19.99", "$143.99"]) assert.ok(content.includes(price), price);
  }
});

test("free read-it-later selection guide answers the free annotation decision with verified alternatives and navigable markup", async () => {
  const path = "/guides/free-read-it-later-app-iphone";
  const response = handleSeoContentRoute(path);
  assert.ok(response, "the existing guide registry must serve the selection guide");
  assert.equal(response.status, 200);
  const html = await response.text();
  assert.ok(html.includes(`<link rel="canonical" href="https://getreaderpod.app${path}" />`));
  assert.match(html, /<h1>Free Read-It-Later Apps for iPhone and iPad<\/h1>/);
  assert.doesNotMatch(html, /<link rel="alternate" hreflang=/, "no untranslated alternate for this English-only guide");
  const rows = [...html.matchAll(/<tr>([\s\S]*?)<\/tr>/g)].map(match => match[1]);
  for (const [name, source, evidence] of [
    ["Safari Reading List", "https://support.apple.com/guide/iphone/save-pages-to-a-reading-list-iph1a4721132/27/ios/27", /Apple Support.*download|Apple Support.*offline/i],
    ["Instapaper", "https://www.instapaper.com/premium", /5 notes per month/],
    ["Matter", "https://apps.apple.com/us/app/matter-reading-app/id1501592184", /unlimited highlighting and note-taking/],
    ["Readwise Reader", "https://readwise.io/read", /30-day trial.*paid subscription/],
  ]) {
    const row = rows.find(row => row.includes(`>${name}</a>`));
    assert.ok(row, name);
    assert.ok(row.includes(`<a href="${source}">${name}</a>`), name + ": canonical official source missing");
    assert.match(row, evidence, name);
  }
  assert.match(rows.find(row => row.startsWith("<td>ReaderPod</td>")), /account.*highlights.*notes/);
  const freeFaq = html.match(/<h3>Can I save and highlight articles in ReaderPod without paying\?<\/h3>\s*<p>([\s\S]*?)<\/p>/)?.[1];
  assert.match(freeFaq, /Free plan.*highlights and notes.*sign in/);
  assert.match(freeFaq, /downloaded article text/);
  const freeLimits = html.match(/<h2>What ReaderPod Free includes<\/h2>([\s\S]*?)<h2>/)?.[1];
  assert.match(freeLimits, /up to 50 RSS feeds/);
  assert.match(freeLimits, /up to 15 distinct translated articles and 30 Folio queries per month/);
  assert.match(freeLimits, /separate daily and monthly AI usage allowances/);
  assert.match(freeLimits, /AI narration and newsletter forwarding.*paid/);
  const cta = html.match(/<section class="cta-box"[^>]*>[\s\S]*?<p>([\s\S]*?)<\/p>/)?.[1];
  assert.match(cta, /Free plan/);
  assert.doesNotMatch(cta, /trial/);
  const hub = await handleSeoContentRoute("/guides").text();
  assert.ok(hub.includes(`href="${path}"`));
  const homepage = enrichHomepageHtml("<html><head></head><body></body></html>");
  assert.ok(homepage.includes(`href="${path}"`));
  const sitemap = await handleSitemapUrls().text();
  const sitemapRow = [...sitemap.matchAll(/<url>[\s\S]*?<\/url>/g)].map(match => match[0]).find(row => row.includes(`<loc>https://getreaderpod.app${path}</loc>`));
  assert.ok(sitemapRow);
  assert.doesNotMatch(sitemapRow, /hreflang=/);

  const llms = await handleLlmsTxt().text();
  assert.equal(llms.split("\n").filter(line => line.includes(`https://getreaderpod.app${path})`)).length, 1);
});
