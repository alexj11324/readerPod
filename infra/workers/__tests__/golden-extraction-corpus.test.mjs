import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import { describe, it } from "node:test";
import { fileURLToPath } from "node:url";

import {
  classifyExtractedAccessState,
  evaluatePaywallPolicy,
  extractArticleFromHtml,
  extractOriginMetadataFromHtml,
  fetchOriginMetadata,
  handleWebExtract,
  PublicArticleShortfall,
  recoveryAccess,
} from "../extract.ts";
import { runSyntheticCanary } from "../canary.ts";
import { buildSectionItems, isVideoOnlyUrl } from "../discover.ts";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const FIXTURES_DIR = path.join(__dirname, "fixtures");

function loadFixture(name) {
  return fs.readFileSync(path.join(FIXTURES_DIR, name), "utf8");
}

function makeExtractRequest(payload) {
  return new Request("https://api.readerpod.app/v1/extract", {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify(payload),
  });
}

describe("L1 Golden Extraction Corpus & L2 Quality Contract", () => {
  it("keeps a publisher's decorative initial joined to its word (#558)", async () => {
    const source = "https://publisher.example/reading-room";
    const paragraph = "The quiet reading room keeps books for anyone who wishes to visit, with a helpful volunteer to answer questions. ";
    const html = `<!doctype html><html><head><title>A public reading room</title></head>
      <body><article><h1>A public reading room</h1>
      <p><strong><span class="dropcap">T</span></strong><span class="bolded">he reading room</span> is open.
      Visit our <a href="/hours">schedule</a> for full details.</p>
      <p><strong><span class="dropcap">A</span></strong> separate reading group meets here. ${paragraph}</p>
      <p><span class="dropcap"><a href="/first-initial">R</a></span><span>ead more about the collection.</span> ${paragraph}</p>
      <p><span class="dropcap">P</span><span hidden>hidden placeholder</span><span>lease browse our catalog.</span> ${paragraph}</p>
      <p>${paragraph.repeat(4)}</p>
      </article></body></html>`;
    const extracted = await extractArticleFromHtml(html, source);
    const prose = extracted.blocks.filter((block) => block.block_type === "paragraph");
    assert.match(prose[0].plain_text, /^The reading room is open\./);
    assert.match(prose[1].plain_text, /^A separate reading group/);
    const link = prose[0].rich_spans?.find((span) => span.kind === "link");
    assert.equal(link?.href, "https://publisher.example/hours");
    assert.equal(prose[0].plain_text.slice(link?.start, link?.end), "schedule");
    assert.ok(prose[2].rich_spans?.some((span) => span.href === "https://publisher.example/first-initial"));
    assert.match(prose[3].plain_text, /^P/);
  });

  it("keeps query-selected public article figures and suppresses duplicate renditions", async () => {
    const source = "https://publisher.example/news/editorial-images";
    const image = (id, width) => `https://cdn.example.com/media?asset=${id}&w=${width}`;
    const figure = (id, width, caption) => `<figure><img src="${image(id, width).replaceAll("&", "&amp;")}" width="800" height="600"><figcaption>${caption}</figcaption></figure>`;
    const html = `<!doctype html><html><head><title>Editorial photo report</title>
      <link rel="canonical" href="${source}"><meta name="author" content="Morgan Field">
      </head><body><article><h1>Editorial photo report</h1>
      <p>${"This report describes how observers document changes in a public park over the course of several months. ".repeat(4)}</p>
      ${figure("river", 800, "River bank at dawn")}
      <p>${"Across the meadow, the local survey recorded a different habitat and noted the arrival of migratory birds. ".repeat(4)}</p>
      ${figure("meadow", 800, "Meadow during spring")}
      <p>${"The project combines observations from volunteers and staff to build a reliable record of seasonal change. ".repeat(4)}</p>
      ${figure("river", 400, "River bank at dawn")}
      </article></body></html>`;
    const originalFetch = globalThis.fetch;
    let originReads = 0;
    globalThis.fetch = async (input) => {
      assert.equal(input instanceof Request ? input.url : String(input), source);
      originReads++;
      return new Response(html, {headers: {"content-type": "text/html; charset=utf-8"}});
    };
    try {
      const response = await handleWebExtract(makeExtractRequest({ url: source }), {});
      const result = await response.json();
      assert.equal(response.status, 200);
      assert.equal(result.access_state, "public_full");
      assert.equal(result.canonical_url, source);
      assert.deepEqual(result.authors, ["Morgan Field"]);
      assert.equal(originReads, 1);
      const figures = result.blocks.filter((block) => block.block_type === "image" || block.block_type === "cover");
      assert.deepEqual(figures.map((block) => [block.media_ref, block.plain_text]), [
        [image("river", 800), "River bank at dawn"],
        [image("meadow", 800), "Meadow during spring"],
      ]);
      assert.ok(result.markdown_body.includes("![River bank at dawn]"));
      assert.ok(result.markdown_body.includes("![Meadow during spring]"));
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("shared metadata-only contract extracts Defuddle/OpenGraph origin metadata without body coupling", () => {
    const html = loadFixture("nyt-longform.html");
    const metadata = extractOriginMetadataFromHtml(
      html,
      "https://www.nytimes.com/2026/04/05/us/politics/elizabeth-warren-trump.html"
    );

    assert.equal(metadata.extraction_scope, "metadata_only");
    assert.equal(metadata.extraction_status, "ok");
    assert.equal(metadata.metadata_provider, "defuddle");
    assert.equal(metadata.title, "Elizabeth Warren Is Back and Ready to Take On Trump and Corporate America");
    assert.deepEqual(metadata.authors, ["Shane Goldmacher"]);
    assert.equal(metadata.publisher, "The New York Times");
    assert.equal(metadata.published_at, "2026-04-05T09:00:00.000Z");
    assert.equal(metadata.cover?.url, "https://static01.nyt.com/images/2026/04/05/us/00warren-facebookJumbo.jpg");
    assert.equal(metadata.cover?.kind, "editorial_image");
    assert.equal(metadata.cover?.source, "open_graph");
    assert.equal(Object.hasOwn(metadata, "blocks"), false);

    const ssrfCover = extractOriginMetadataFromHtml(
      `<html><head><title>x</title><meta property="og:image" content="http://169.254.169.254/latest/meta-data"></head></html>`,
      "https://publisher.example/story"
    );
    assert.equal(ssrfCover.cover, null, "private/link-local image URLs must be rejected before any probe");
  });

  it("full-content extraction and metadata-only extraction publish the same canonical article identity", async () => {
    const html = `<!doctype html><html lang="en"><head>
      <link rel="canonical" href="https://publisher.example/news/canonical-story">
      <meta property="og:title" content="Canonical Story">
      <meta property="og:site_name" content="Publisher Example">
      <meta property="og:image" content="https://cdn.example.com/hero.jpg">
      </head><body><article><p>${"This is a sufficiently long paragraph of real editorial prose for extraction. ".repeat(5)}</p><p>${"A second paragraph keeps the mature extractor above its prose threshold. ".repeat(4)}</p></article></body></html>`;
    const [metadata, full] = await Promise.all([
      Promise.resolve(extractOriginMetadataFromHtml(html, "https://publisher.example/news/canonical-story?utm_source=share")),
      extractArticleFromHtml(html, "https://publisher.example/news/canonical-story?utm_source=share"),
    ]);

    assert.equal(metadata.canonical_url, "https://publisher.example/news/canonical-story");
    assert.equal(full.canonical_url, metadata.canonical_url);
    assert.equal(full.hero_image_url, metadata.cover?.url);
  });

  it("rejects cross-site canonical identity claims and resolves document-relative media against the fetched URL", async () => {
    const crossSite = `<!doctype html><html><head>
      <link rel="canonical" href="https://unrelated.example/their-article">
      <meta property="og:title" content="Poisoned Claim">
      </head><body></body></html>`;
    const poisoned = extractOriginMetadataFromHtml(crossSite, "https://publisher.example/news/story");
    assert.equal(
      poisoned.canonical_url,
      "https://publisher.example/news/story",
      "publisher-controlled canonical metadata must not re-key content under another site's URL"
    );

    const sameSiteCanonicalDifferentDirectory = `<!doctype html><html><head>
      <link rel="canonical" href="https://publisher.example/canonical/story">
      <meta property="og:title" content="Relative Media Story">
      <meta property="og:image" content="images/hero.jpg">
      <script type="application/ld+json">${JSON.stringify({
        "@context": "https://schema.org",
        "@type": "VideoObject",
        embedUrl: "https://www.youtube.com/embed/abc123",
        thumbnailUrl: "images/video-poster.jpg",
      })}</script>
      </head><body><article><p>${"Enough editorial prose for a full extraction fixture. ".repeat(12)}</p><p>${"A second paragraph keeps extraction above threshold. ".repeat(8)}</p></article></body></html>`;
    const effectiveUrl = "https://publisher.example/news/story";
    const metadata = extractOriginMetadataFromHtml(sameSiteCanonicalDifferentDirectory, effectiveUrl);
    assert.equal(metadata.canonical_url, "https://publisher.example/canonical/story");
    assert.equal(metadata.cover?.url, "https://publisher.example/news/images/hero.jpg");

    const full = await extractArticleFromHtml(sameSiteCanonicalDifferentDirectory, effectiveUrl);
    assert.equal(full.canonical_url, "https://publisher.example/canonical/story");
    assert.equal(full.hero_video_poster_url, "https://publisher.example/news/images/video-poster.jpg");
  });

  it("bot-challenge shells never become public_full and preserve only evidenced metadata as access-restricted", async () => {
    const challengeHtml = `<!doctype html><html lang="en"><head>
      <title>Bloomberg - Are you a robot?</title>
      <link rel="canonical" href="https://www.bloomberg.com/news/articles/2026-12-09/example-story">
      <meta property="og:title" content="Real Bloomberg Story Title">
      <meta property="og:site_name" content="Bloomberg">
      <meta property="og:image" content="https://assets.bwbx.io/images/story/1200x800.jpg">
      </head><body><main>
      <h1>Are you a robot?</h1>
      <p>We've detected unusual activity from your computer network.</p>
      <p>To continue, please click the box below to let us know you're not a robot.</p>
      <p>Please make sure your browser supports JavaScript and cookies and that you are not blocking them from loading.</p>
      </main></body></html>`;

    const metadata = extractOriginMetadataFromHtml(
      challengeHtml,
      "https://www.bloomberg.com/news/articles/2026-12-09/example-story"
    );
    assert.equal(metadata.extraction_status, "partial");
    assert.equal(metadata.access_state, "access_restricted");
    assert.equal(metadata.failure_reason, "bot_challenge_shell");
    assert.equal(metadata.title, "Real Bloomberg Story Title");
    assert.equal(metadata.cover?.url, "https://assets.bwbx.io/images/story/1200x800.jpg");
    assert.ok(metadata.evidence.includes("bot_challenge_shell"));

    const full = await extractArticleFromHtml(
      challengeHtml,
      "https://www.bloomberg.com/news/articles/2026-12-09/example-story"
    );
    assert.equal(full.access_state, "fetch_failed");
    assert.equal(full.fallback_reason, "bot_challenge_shell");
    assert.equal(full.blocks.length, 0, "bot-wall prose must not be stored as article content");

    const metadataOnlyWall = extractOriginMetadataFromHtml(
      `<!doctype html><html><head><title>Are you a robot?</title></head><body><p>We've detected unusual activity from your computer network.</p><p>Verify you are human. Please make sure your browser supports JavaScript and cookies.</p></body></html>`,
      "https://www.bloomberg.com/news/articles/2026-12-09/no-evidence-story"
    );
    assert.equal(metadataOnlyWall.extraction_status, "failed");
    assert.equal(metadataOnlyWall.access_state, "access_restricted");
    assert.equal(metadataOnlyWall.cover, null);
  });

  it("thin HTTP-200 dynamic article shells are partial extraction instead of false public_full", async () => {
    const scriptPayload = `<script type="application/json">${"{\"component\":true}".repeat(700)}</script>`;
    const thinHtml = `<!doctype html><html><head><title>Dynamic shell</title>${scriptPayload}${scriptPayload}${scriptPayload}</head><body><article><p>Only a tiny visible fragment survived rendering.</p></article></body></html>`;
    assert.ok(thinHtml.length > 20_000);
    const full = await extractArticleFromHtml(thinHtml, "https://publisher.example/dynamic-shell");
    assert.equal(full.access_state, "partial_extraction");
    assert.equal(full.fallback_reason, "http200_incomplete");
  });

  it("metadata-only fetch reuses URL Resolver's single safe response and blocks SSRF before network access", async () => {
    const html = `<!doctype html><html lang="en"><head>
      <link rel="canonical" href="https://publisher.example/news/real-story">
      <meta property="og:title" content="Real Story">
      <meta property="og:site_name" content="Publisher Example">
      <meta property="og:image" content="/img/hero.jpg">
      <meta property="og:image:width" content="1200">
      <meta property="og:image:height" content="675">
      <meta name="author" content="Jane Doe">
      </head><body><article>Full body bytes are outside this contract.</article></body></html>`;
    const originalFetch = globalThis.fetch;
    let originFetchCount = 0;
    globalThis.fetch = async () => {
      originFetchCount += 1;
      return new Response(html, { status: 200, headers: { "Content-Type": "text/html; charset=utf-8" } });
    };

    try {
      const metadata = await fetchOriginMetadata("https://publisher.example/news/real-story?utm_source=aggregator");
      assert.equal(metadata.extraction_status, "ok");
      assert.equal(metadata.canonical_url, "https://publisher.example/news/real-story");
      assert.equal(metadata.publisher, "Publisher Example");
      assert.equal(metadata.cover?.url, "https://publisher.example/img/hero.jpg");
      assert.equal(metadata.cover?.width, 1200);
      assert.equal(metadata.cover?.height, 675);
      assert.equal(originFetchCount, 1, "URL Resolver prefetch must be reused rather than double-fetching the origin");

      const blockedCountBefore = originFetchCount;
      const blocked = await fetchOriginMetadata("http://127.0.0.1:8000/admin");
      assert.equal(blocked.extraction_status, "failed");
      assert.equal(blocked.access_state, "access_restricted");
      assert.equal(originFetchCount, blockedCountBefore, "SSRF-blocked URL must not reach fetch");

      globalThis.fetch = async () => new Response("<html><head><title>denied</title></head></html>", {
        status: 403,
        headers: { "Content-Type": "text/html" },
      });
      const restricted = await fetchOriginMetadata("https://publisher.example/restricted-story");
      assert.equal(restricted.extraction_status, "failed");
      assert.equal(restricted.access_state, "access_restricted");
      assert.equal(restricted.failure_reason, "http_403");
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("Fixture 1 (NYT longform): extracts <picture><source srcset>, promotes cover without duplication, preserves inline figure + caption, and enforces allowlist policy", async () => {
    const html = loadFixture("nyt-longform.html");
    const url = "https://www.nytimes.com/2026/04/05/us/politics/elizabeth-warren-trump.html";

    const response = await handleWebExtract(makeExtractRequest({ url, html }));
    assert.equal(response.status, 200);
    const data = await response.json();

    assert.equal(data.title, "Elizabeth Warren Is Back and Ready to Take On Trump and Corporate America");
    assert.deepEqual(data.authors, ["Shane Goldmacher"]);
    assert.equal(data.is_paywall_allowlisted, false);
    assert.equal(data.paywall_policy, "open_web");
    assert.ok(data.hero_image_url, "Expected non-null hero_image_url (cover_image_url)");

    const coverBlocks = data.blocks.filter((b) => b.block_type === "cover");
    const inlineImages = data.blocks.filter((b) => b.block_type === "image");
    const paragraphs = data.blocks.filter((b) => b.block_type === "paragraph");

    assert.equal(coverBlocks.length, 1, "Expected exactly 1 cover block");
    assert.ok(inlineImages.length >= 1, `Expected >= 1 inline image block, got ${inlineImages.length}`);
    assert.ok(
      inlineImages.some((b) => b.media_ref?.includes("00warren-hearing-superJumbo.jpg")),
      "Expected inline <picture><source srcset> image URL to be extracted"
    );
    assert.ok(
      inlineImages.some((b) => b.plain_text.includes("Senate Banking Committee")),
      "Expected inline <figcaption> caption to be preserved"
    );
    // Zero duplicate cover + body lead image
    assert.equal(
      inlineImages.some((b) => b.media_ref?.includes("00warren-superJumbo.jpg") || b.media_ref?.includes("00warren-facebookJumbo.jpg")),
      false,
      "Lead hero image must not be duplicated in inline image blocks"
    );
    assert.ok(paragraphs.length >= 3, `Expected >= 3 paragraphs, got ${paragraphs.length}`);

    // L2 Quality Signals contract
    assert.ok(data.quality_signals, "Expected quality_signals on response");
    assert.ok(data.quality_signals.raw_img_count >= 2, `Expected raw_img_count >= 2, got ${data.quality_signals.raw_img_count}`);
    assert.ok(data.quality_signals.extracted_image_count >= 2, `Expected extracted_image_count >= 2, got ${data.quality_signals.extracted_image_count}`);
    assert.equal(data.quality_signals.has_cover_image, true);
    assert.ok(data.quality_signals.word_count >= 100);
    assert.ok(data.quality_signals.image_retention_ratio >= 0.5);
  });

  it("Fixture 1b (NYT markdown fallback via Exa/Firecrawl/Apify): promotes hero_image_url to cover block with zero duplication", async () => {
    const url = "https://www.nytimes.com/2026/04/05/us/politics/elizabeth-warren-trump.html";
    const originalFetch = globalThis.fetch;
    globalThis.fetch = async (input) => {
      const target = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
      if (target.includes("nytimes.com")) {
        return new Response("Forbidden", { status: 403 });
      }
      if (target === "https://api.exa.ai/contents") {
        return Response.json({
          results: [
            {
              url,
              title: "Elizabeth Warren Is Back and Ready to Take On Trump and Corporate America",
              author: "Shane Goldmacher",
              publishedDate: "2026-04-05T09:00:00Z",
              image: "https://static01.nyt.com/images/2026/04/05/us/00warren-facebookJumbo.jpg",
              text: [
                "WASHINGTON — For more than a decade, Senator Elizabeth Warren has built her political identity around challenging concentrated corporate power.",
                "",
                "Now, as the White House pursues sweeping deregulation and tariffs, Ms. Warren is stepping back into the center of the Democratic Party's economic debate.",
                "",
                "![Hearing room](https://static01.nyt.com/images/2026/04/05/us/00warren-hearing-superJumbo.jpg)",
                "",
                "Allies and critics alike said her return reflects a broader shift inside the party toward economic populism and consumer protection.",
              ].join("\n"),
            },
          ],
        });
      }
      throw new Error(`Unexpected fetch URL: ${target}`);
    };

    try {
      // 1. Default fail-closed: paid Exa fallback MUST NOT execute without explicit ALLOW_PAID_EXTRACTION_FALLBACK=true
      const blockedDefault = await handleWebExtract(makeExtractRequest({ url }), {
        EXA_API_KEY: "test-exa-key",
      });
      assert.equal(blockedDefault.status, 502);

      // 2. Discover context ALWAYS blocks paid fallback even if ALLOW_PAID_EXTRACTION_FALLBACK=true
      const blockedDiscover = await handleWebExtract(
        makeExtractRequest({ url, context: "discover" }),
        { EXA_API_KEY: "test-exa-key", ALLOW_PAID_EXTRACTION_FALLBACK: "true" }
      );
      assert.equal(blockedDiscover.status, 502);

      // 3. Explicitly approved user-initiated extraction allows Exa markdown fallback & promotes cover cleanly
      const response = await handleWebExtract(makeExtractRequest({ url }), {
        EXA_API_KEY: "test-exa-key",
        ALLOW_PAID_EXTRACTION_FALLBACK: "true",
      });
      assert.equal(response.status, 200);
      const data = await response.json();
      assert.equal(data.extractor_provider, "exa_contents");
      assert.equal(data.is_paywall_allowlisted, false);
      assert.equal(data.blocks.filter((b) => b.block_type === "cover").length, 1, "Markdown fallback must promote hero_image_url to cover block");
      assert.equal(data.blocks.filter((b) => b.block_type === "image").length, 1, "Inline markdown image must be preserved");
      assert.equal(data.quality_signals.has_cover_image, true);
      assert.equal(data.quality_signals.extracted_image_count, 2);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("Firecrawl Cloud fallback uses shared v2 AI Gateway BYOK transport with cost-gate admission", async () => {
    const url = "https://www.nytimes.com/2026/04/05/us/politics/elizabeth-warren-trump.html";
    const gatewayUrl = "https://gateway.ai.cloudflare.com/v1/d8f6630c7869111a5139bc5ed4d24ace/readerpod-ai-gateway/custom-firecrawl/v2/scrape";
    const originalFetch = globalThis.fetch;
    const seen = [];
    globalThis.fetch = async (input, init) => {
      const target = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
      if (target.includes("nytimes.com")) {
        return new Response("Forbidden", { status: 403 });
      }
      if (target === gatewayUrl) {
        seen.push({ target, headers: init?.headers || {}, body: JSON.parse(String(init?.body || "{}")) });
        return Response.json({
          success: true,
          data: {
            markdown: [
              "# Elizabeth Warren Is Back and Ready to Take On Trump and Corporate America",
              "",
              "WASHINGTON — For more than a decade, Senator Elizabeth Warren has built her political identity around challenging concentrated corporate power.",
              "",
              "Now, as the White House pursues sweeping deregulation and tariffs, Ms. Warren is stepping back into the center of the Democratic Party's economic debate.",
              "",
              "Allies and critics alike said her return reflects a broader shift inside the party toward economic populism and consumer protection.",
            ].join("\n"),
            metadata: {
              title: "Elizabeth Warren Is Back and Ready to Take On Trump and Corporate America",
              author: "Shane Goldmacher",
              ogImage: "https://static01.nyt.com/images/2026/04/05/us/00warren-facebookJumbo.jpg",
              sourceURL: url,
              statusCode: 200,
            },
          },
        });
      }
      throw new Error(`Unexpected fetch URL: ${target}`);
    };

    try {
      const response = await handleWebExtract(makeExtractRequest({ url }), {
        CF_AIG_TOKEN: "aig-test-token",
        CF_AIG_FIRECRAWL_PROVIDER: "custom-firecrawl",
        ALLOW_PAID_EXTRACTION_FALLBACK: "true",
      });
      assert.equal(response.status, 200);
      const data = await response.json();
      assert.equal(data.extractor_provider, "firecrawl");
      assert.equal(seen.length, 1);
      assert.equal(seen[0].body.url, url);
      assert.deepEqual(seen[0].body.formats, ["markdown", "html"]);
      assert.equal(seen[0].body.onlyMainContent, true);
      assert.equal(seen[0].headers["cf-aig-authorization"], "Bearer aig-test-token");
      assert.equal(Object.hasOwn(seen[0].headers, "Authorization"), false, "AI Gateway BYOK must inject the provider key");
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("does not double-bill Firecrawl when wrapper resolution spent a scrape without finding a publisher URL", async () => {
    const appleUrl = "https://apple.news/AwrapperWithoutPublisherTarget";
    const firecrawlUrl = "https://api.firecrawl.dev/v2/scrape";
    const originalFetch = globalThis.fetch;
    let firecrawlCalls = 0;
    globalThis.fetch = async (input) => {
      const target = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
      if (target === appleUrl) {
        return new Response("Temporarily Unavailable", { status: 503 });
      }
      if (target === firecrawlUrl) {
        firecrawlCalls += 1;
        return Response.json({
          success: true,
          data: {
            markdown: "Wrapper recovery text without publisher metadata.",
            metadata: { title: "Wrapper Only" },
          },
        });
      }
      throw new Error(`Unexpected fetch URL: ${target}`);
    };

    try {
      const response = await handleWebExtract(makeExtractRequest({ url: appleUrl, context: "import" }), {
        FIRECRAWL_API_KEY: "fc-test-key",
        ALLOW_PAID_EXTRACTION_FALLBACK: "true",
      });
      assert.equal(response.status, 502, "transient wrapper resolution failure must not become a successful empty article payload");
      const data = await response.json();
      assert.equal(data.code, "URL_RESOLUTION_FAILED");
      assert.equal(firecrawlCalls, 1, "the resolver's paid wrapper scrape must suppress a second Firecrawl Cloud scrape for the same import");
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("Fixture 2 (WeChat Official Account): extracts data-src editorial image, strips 作者头像/qrcode/emoji noise, and preserves tight CJK without space tearing", async () => {
    const html = loadFixture("wechat-official-account.html");
    const url = "https://mp.weixin.qq.com/s/test-article-2026";

    const data = await extractArticleFromHtml(html, url);
    assert.equal(data.title, "人工智能如何重塑深度阅读体验");
    assert.deepEqual(data.authors, ["晚点LatePost · 林晴"]);

    const inlineImages = data.blocks.filter((b) => b.block_type === "image");
    assert.equal(inlineImages.length, 1, `Expected exactly 1 real editorial image, got ${inlineImages.length}`);
    assert.equal(
      inlineImages[0].media_ref,
      "https://mmbiz.qpic.cn/mmbiz_jpg/editorial-chart-2026/640?wx_fmt=jpeg"
    );

    // Ensure noise images were stripped
    const allMediaRefs = data.blocks.map((b) => b.media_ref || "").join(" ");
    assert.equal(allMediaRefs.includes("noise-author-head"), false, "作者头像 must be filtered out");
    assert.equal(allMediaRefs.includes("noise-qrcode"), false, "qrcode must be filtered out");
    assert.equal(allMediaRefs.includes("emoji/smile.png"), false, "16x16 emoji must be filtered out");

    // Ensure zero CJK space tearing across <span> splits
    const allParagraphText = data.blocks
      .filter((b) => b.block_type === "paragraph")
      .map((b) => b.plain_text)
      .join("\n");
    assert.ok(
      allParagraphText.includes("人工智能正在重塑阅读体验，越来越多的读者开始使用结构化工具整理长文与笔记。"),
      `CJK space tearing detected in: ${allParagraphText}`
    );
    assert.ok(
      allParagraphText.includes("新一代阅读器通过精准的正文提取、双语对照与段落级语音朗读"),
      `CJK space tearing detected in second span-split paragraph: ${allParagraphText}`
    );
    assert.equal(allParagraphText.includes("长按识别二维码"), false, "WeChat QR promo line must be filtered out");

    // L2 quality signals
    assert.equal(data.quality_signals.raw_img_count, 1);
    assert.equal(data.quality_signals.extracted_image_count, 1);
    assert.equal(data.quality_signals.image_retention_ratio, 1);
  });

  it("Fixture 3 (Personal blog / essay): extracts full text, clean title & author, and classifies as open_web", async () => {
    const html = loadFixture("personal-blog-essay.html");
    const url = "https://www.oliverburkeman.com/river";

    const response = await handleWebExtract(makeExtractRequest({ url, html }));
    assert.equal(response.status, 200);
    const data = await response.json();

    assert.equal(data.title, "The Antidote to Productivity Anxiety");
    assert.deepEqual(data.authors, ["Oliver Burkeman"]);
    assert.equal(data.paywall_policy, "open_web");
    assert.equal(data.is_paywall_allowlisted, false);

    const paragraphs = data.blocks.filter((b) => b.block_type === "paragraph");
    assert.ok(paragraphs.length >= 4, `Expected >= 4 paragraphs, got ${paragraphs.length}`);
    assert.ok(data.quality_signals.word_count >= 120);
  });

  it("Fixture 4 (Factual paywall & owner hold wsj.com & ft.com): enforces factual paywall handoff and Discover owner hold with zero Exa/Firecrawl/Apify calls", async () => {
    const originalFetch = globalThis.fetch;
    const calledUrls = [];

    globalThis.fetch = async (input) => {
      const target = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
      calledUrls.push(target);
      if (target.includes("wsj.com")) {
        return new Response("Unauthorized", {
          status: 401,
          headers: { "Content-Type": "text/html; charset=utf-8" },
        });
      }
      if (target.includes("ft.com")) {
        return new Response(
          `<!doctype html><html><head><title>Markets React to Rate Decision</title><script type="application/ld+json">{"@type":"NewsArticle","isAccessibleForFree":false}</script></head><body><article><h1>Markets React to Rate Decision</h1><p>Global bond yields shifted after central bankers signaled a longer pause.</p></article></body></html>`,
          { status: 200, headers: { "Content-Type": "text/html; charset=utf-8" } }
        );
      }
      throw new Error(`Forbidden paid/scraper call made to: ${target}`);
    };

    try {
      for (const paywalledUrl of [
        "https://www.wsj.com/markets/bonds/sample-rate-decision",
        "https://www.ft.com/content/12345678-sample-article",
      ]) {
        const policy = evaluatePaywallPolicy(paywalledUrl);
        assert.equal(policy.paywallPolicy, "open_web");
        assert.equal(policy.isPaywallAllowlisted, false);

        // Discover context enforces owner-held paywall list with 404 NO_PUBLIC_BODY and zero fetches
        const discoverResp = await handleWebExtract(
          makeExtractRequest({ url: paywalledUrl, context: "discover" }),
          {
            EXA_API_KEY: "should-never-be-called",
            FIRECRAWL_API_KEY: "should-never-be-called",
            APIFY_API_TOKEN: "should-never-be-called",
            ALLOW_PAID_EXTRACTION_FALLBACK: "true",
          }
        );
        assert.equal(discoverResp.status, 404);
        assert.equal((await discoverResp.json()).code, "NO_PUBLIC_BODY");

        // User-initiated extract enforces factual HTTP 401/402 & JSON-LD isAccessibleForFree:false with zero paid escalation
        const response = await handleWebExtract(makeExtractRequest({ url: paywalledUrl }), {
          EXA_API_KEY: "should-never-be-called",
          FIRECRAWL_API_KEY: "should-never-be-called",
          APIFY_API_TOKEN: "should-never-be-called",
          ALLOW_PAID_EXTRACTION_FALLBACK: "true",
        });
        assert.equal(response.status, 200);
        const data = await response.json();
        assert.equal(data.paywall_policy, "open_web");
        assert.equal(data.is_paywall_allowlisted, false);
        assert.ok(
          data.access_state === "paywall_preview" || data.access_state === "paywall_direct",
          `Expected factual paywall state for ${paywalledUrl}, got ${data.access_state}`
        );
      }

      assert.equal(
        calledUrls.some((u) => u.includes("exa.ai") || u.includes("firecrawl.dev") || u.includes("apify.com")),
        false,
        `Paid fallback providers must NEVER be called for factual paywalls. Called: ${calledUrls.join(", ")}`
      );
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("Fixture 5 (L2 Extraction Quality Contract): zero silent image drops on editorial fixtures + emits PostHog extraction_image_drop telemetry when images are dropped", async () => {
    // Part A: Assert zero silent image drops across all image-bearing golden fixtures
    const imageFixtures = [
      {
        name: "nyt-longform.html",
        url: "https://www.nytimes.com/2026/04/05/us/politics/elizabeth-warren-trump.html",
      },
      {
        name: "wechat-official-account.html",
        url: "https://mp.weixin.qq.com/s/test-article-2026",
      },
    ];

    for (const fixture of imageFixtures) {
      const result = await extractArticleFromHtml(loadFixture(fixture.name), fixture.url);
      const q = result.quality_signals;
      assert.ok(q, `${fixture.name}: missing quality_signals`);
      assert.ok(q.raw_img_count > 0, `${fixture.name}: expected raw_img_count > 0`);
      assert.ok(
        q.extracted_image_count > 0 || q.has_cover_image,
        `${fixture.name}: silent image drop! raw_img_count=${q.raw_img_count}, extracted_image_count=${q.extracted_image_count}, has_cover_image=${q.has_cover_image}`
      );
      assert.ok(q.image_retention_ratio > 0, `${fixture.name}: expected image_retention_ratio > 0`);
    }

    // Part B: Verify L2 PostHog telemetry fires `extraction_image_drop` when a raw editorial image is dropped by Readability
    const syntheticDropHtml = `<!doctype html>
      <html>
        <head><title>Synthetic Image Drop Test</title></head>
        <body>
          <div class="orphan-media-outside-article">
            <img src="https://example.com/images/lead-photo.jpg" alt="Lead editorial photo" width="800" height="500">
          </div>
          <article>
            <h1>Synthetic Image Drop Test</h1>
            <p>This is the first long paragraph of an essay that Readability selects as the primary article body without including the detached image above it.</p>
            <p>This is the second substantial paragraph ensuring Readability scores this container far higher than the sibling wrapper containing the photograph.</p>
            <p>This is the third paragraph confirming the article has plenty of clean prose while zero images survived into the extracted blocks.</p>
          </article>
        </body>
      </html>`;

    const posthogEvents = [];
    const originalFetch = globalThis.fetch;
    globalThis.fetch = async (input, init) => {
      const target = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
      if (target.includes("posthog.com/capture")) {
        posthogEvents.push(JSON.parse(String(init?.body || "{}")));
        return Response.json({ status: 1 });
      }
      throw new Error(`Unexpected fetch URL: ${target}`);
    };

    const waitUntilPromises = [];
    const mockCtx = {
      waitUntil(promise) {
        waitUntilPromises.push(promise);
      },
    };

    try {
      const response = await handleWebExtract(
        makeExtractRequest({
          url: "https://example.com/essays/image-drop-test",
          html: syntheticDropHtml,
        }),
        { POSTHOG_PROJECT_TOKEN: "phc_test_key" },
        mockCtx
      );
      await Promise.all(waitUntilPromises);

      assert.equal(response.status, 200);
      const data = await response.json();
      assert.equal(data.quality_signals.raw_img_count, 1);
      assert.equal(data.quality_signals.extracted_image_count, 0);
      assert.equal(data.quality_signals.has_cover_image, false);
      assert.equal(data.quality_signals.image_retention_ratio, 0);

      const dropEvent = posthogEvents.find((e) => e.event === "extraction_image_drop");
      assert.ok(dropEvent, `Expected PostHog extraction_image_drop event, got: ${JSON.stringify(posthogEvents)}`);
      assert.equal(dropEvent.properties.domain, "example.com");
      assert.equal(dropEvent.properties.raw_img_count, 1);
      assert.equal(dropEvent.properties.extractor_provider, "dom_defuddle");
      assert.ok(dropEvent.properties.word_count > 0);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("Fixture 6 (Substack newsletter): extracts <picture> diagram, cover hero, author, and body prose", async () => {
    const html = loadFixture("substack-newsletter.html");
    const url = "https://stratechery.substack.com/p/second-wave-edge-compute";
    const response = await handleWebExtract(makeExtractRequest({ url, html }));
    assert.equal(response.status, 200);
    const data = await response.json();
    assert.equal(data.title, "The Second Wave of Edge Compute");
    assert.deepEqual(data.authors, ["Ben Thompson"]);
    assert.equal(data.paywall_policy, "open_web");
    assert.ok(data.hero_image_url?.includes("edge-hero.png"));
    assert.ok(data.blocks.some((b) => b.block_type === "image" && b.media_ref?.includes("diagram-1.png")));
    assert.ok(data.blocks.filter((b) => b.block_type === "paragraph").length >= 3);
  });

  it("Fixture 7 (Medium article): preserves cover, inline figure caption, and blockquote", async () => {
    const html = loadFixture("medium-article.html");
    const url = "https://medium.com/@elena/designing-calm-typography-for-bilingual-readers";
    const response = await handleWebExtract(makeExtractRequest({ url, html }));
    assert.equal(response.status, 200);
    const data = await response.json();
    assert.equal(data.title, "Designing Calm Typography for Bilingual Readers");
    assert.deepEqual(data.authors, ["Elena Rostova"]);
    assert.ok(data.hero_image_url?.includes("calm-typography-hero.jpeg"));
    assert.ok(data.blocks.some((b) => b.block_type === "image" && b.media_ref?.includes("line-height-grid.png")));
    assert.ok(data.blocks.some((b) => b.plain_text.includes("Good bilingual typography disappears")));
  });

  it("Fixture 8 (X/Twitter thread): extracts ordered multi-post thread cleanly", async () => {
    const html = loadFixture("x-thread.html");
    const url = "https://x.com/karpathy/status/192837465001";
    const response = await handleWebExtract(makeExtractRequest({ url, html }));
    assert.equal(response.status, 200);
    const data = await response.json();
    assert.equal(data.title, "Why Tokenization Still Trips Up Frontier LLMs");
    assert.deepEqual(data.authors, ["Andrej Karpathy"]);
    const joined = data.blocks.map((b) => b.plain_text).join("\n");
    assert.ok(joined.includes("1/ Many bizarre LLM failure modes"));
    assert.ok(joined.includes("4/ Always test your JSON parsers"));
  });

  it("Fixture 9 (YouTube transcript): preserves timestamped paragraphs and thumbnail cover", async () => {
    const html = loadFixture("youtube-transcript.html");
    const url = "https://www.youtube.com/watch?v=swift6demo26";
    const response = await handleWebExtract(makeExtractRequest({ url, html }));
    assert.equal(response.status, 200);
    const data = await response.json();
    assert.equal(data.title, "WWDC Deep Dive: Swift 6 Concurrency Without Data Races");
    assert.ok(data.hero_image_url?.includes("maxresdefault.jpg"));
    const joined = data.blocks.map((b) => b.plain_text).join("\n");
    assert.ok(joined.includes("[00:00]"));
    assert.ok(joined.includes("OSAllocatedUnfairLock"));
  });

  it("Fixture 10 (Podcast RSS XML): rejects raw RSS feed cleanly with structured error instead of crashing", async () => {
    const rssXml = loadFixture("podcast-rss.xml");
    const url = "https://feeds.acquired.fm/acquired.xml";
    const originalFetch = globalThis.fetch;
    globalThis.fetch = async (input) => {
      const target = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
      if (target === url) {
        return new Response(rssXml, {
          status: 200,
          headers: { "Content-Type": "application/rss+xml; charset=utf-8" },
        });
      }
      throw new Error(`Unexpected fetch URL: ${target}`);
    };
    try {
      const response = await handleWebExtract(makeExtractRequest({ url }), {});
      assert.ok(response.status >= 400 && response.status < 500, `Expected 4xx for raw RSS XML, got ${response.status}`);
      const data = await response.json();
      assert.ok(data.code || data.message, "Expected structured JSON error payload");
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("Fixture 11 (GBK Chinese article): decodes GBK metadata & preserves clean Chinese paragraphs", async () => {
    const html = loadFixture("gbk-chinese-article.html");
    const url = "https://legacy-tech.cn/articles/gbk-typography.html";
    const data = await extractArticleFromHtml(html, url);
    assert.equal(data.title, "中文长文排版与编码兼容性观察");
    assert.deepEqual(data.authors, ["陈思远"]);
    const joined = data.blocks.map((b) => b.plain_text).join("\n");
    assert.ok(joined.includes("GBK 或 GB2312 字符编码"));
    assert.ok(data.blocks.filter((b) => b.block_type === "paragraph").length >= 3);
  });

  it("Fixture 12 (Shift-JIS Japanese article): extracts clean Japanese prose without corruption", async () => {
    const html = loadFixture("shift-jis-japanese-article.html");
    const url = "https://jp-typography.example.jp/articles/digital-reading.html";
    const data = await extractArticleFromHtml(html, url);
    assert.equal(data.title, "日本のデジタル読書と組版の美学");
    assert.deepEqual(data.authors, ["佐藤健太"]);
    const joined = data.blocks.map((b) => b.plain_text).join("\n");
    assert.ok(joined.includes("漢字・ひらがな・カタカナ"));
    assert.ok(data.blocks.filter((b) => b.block_type === "paragraph").length >= 3);
  });

  it("Fixture 13 (Paywalled preview - Bloomberg): detects factual paywall_preview without domain denylist", async () => {
    const html = loadFixture("paywalled-preview.html");
    const url = "https://www.bloomberg.com/news/articles/2026-05-01/sovereign-ai-cloud-race";
    const originalFetch = globalThis.fetch;
    globalThis.fetch = async (input) => {
      const target = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
      if (target.includes("bloomberg.com")) {
        return new Response(html, { status: 200, headers: { "Content-Type": "text/html; charset=utf-8" } });
      }
      throw new Error(`Unexpected fetch URL: ${target}`);
    };
    try {
      const response = await handleWebExtract(makeExtractRequest({ url }), {});
      assert.equal(response.status, 200);
      const data = await response.json();
      assert.equal(data.paywall_policy, "open_web");
      assert.equal(data.is_paywall_allowlisted, false);
      assert.equal(data.access_state, "paywall_preview");
      assert.equal(data.fallback_reason, "paywall_teaser_detected");
      assert.equal(data.title, "Inside the Sovereign AI Cloud Race");
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("Fixture 14 (Malformed HTML): recovers clean paragraphs and strips inline <script>/<style> payloads", async () => {
    const html = loadFixture("malformed-html.html");
    const url = "https://indie-blog.example.org/broken-markup";
    const data = await extractArticleFromHtml(html, url);
    assert.equal(data.title, "Surviving Broken Markup in the Wild");
    const joined = data.blocks.map((b) => b.plain_text).join("\n");
    assert.ok(joined.includes("resilient DOM extractor"));
    assert.equal(joined.includes("MUST_NOT_APPEAR_IN_TEXT"), false, "Inline script text must be stripped");
    assert.equal(joined.includes(".ad-banner"), false, "Inline style text must be stripped");
    assert.ok(data.blocks.filter((b) => b.block_type === "paragraph").length >= 3);
  });

  it("Fixture 15 (The Guardian illustrated): extracts hero + inline illustration without duplicating lead cover", async () => {
    const html = loadFixture("guardian-illustrated.html");
    const url = "https://www.theguardian.com/lifeandstyle/2020/sep/04/oliver-burkemans-last-column";
    const response = await handleWebExtract(makeExtractRequest({ url, html }));
    assert.equal(response.status, 200);
    const data = await response.json();
    assert.equal(data.title, "The Eight Secrets to a Fairly Fulfilled Life");
    assert.deepEqual(data.authors, ["Oliver Burkeman"]);
    assert.equal(data.paywall_policy, "open_web");
    assert.equal(data.blocks.filter((b) => b.block_type === "cover").length, 1);
    const inlineImages = data.blocks.filter((b) => b.block_type === "image");
    assert.equal(inlineImages.length, 1);
    assert.ok(inlineImages[0].media_ref?.includes("guardian-burkeman-inline"));
    assert.equal(data.quality_signals.has_cover_image, true);
  });

  it("Fixture 16 (Aeon essay + WSJ/FT fixture parity): extracts long-form Aeon essay and verifies WSJ/FT fixtures exist", async () => {
    const aeonHtml = loadFixture("aeon-essay.html");
    const aeonRes = await handleWebExtract(
      makeExtractRequest({ url: "https://aeon.co/essays/how-maps-invented-modern-memory", html: aeonHtml })
    );
    assert.equal(aeonRes.status, 200);
    const aeon = await aeonRes.json();
    assert.equal(aeon.title, "How Maps Invented Modern Memory");
    assert.deepEqual(aeon.authors, ["Clara Hendricks"]);
    assert.equal(aeon.paywall_policy, "open_web");
    assert.ok(aeon.blocks.filter((b) => b.block_type === "paragraph").length >= 4);

    // Verify WSJ & FT fixture files parse metadata cleanly under paywall policy
    const wsjHtml = loadFixture("wsj-paywall.html");
    const ftHtml = loadFixture("ft-paywall.html");
    assert.ok(wsjHtml.includes("Markets React to Central Bank Rate Pause"));
    assert.ok(ftHtml.includes("European Chipmakers Reassess Supply Chains"));

    // Confirm corpus contains >= 15 fixture files
    const fixtureFiles = fs.readdirSync(FIXTURES_DIR).filter((f) => !f.startsWith("."));
    assert.ok(fixtureFiles.length >= 15, `Expected >= 15 fixtures, found ${fixtureFiles.length}`);
  });

  it("Fixture 18 (Aeon video hero): extracts playable video block at blocks[0] with embed_url, poster, duration_seconds, zero static cover, and excludes video URLs from Discover text-reading sections", async () => {
    const html = loadFixture("aeon-video.html");
    const url = "https://aeon.co/videos/dexterity-yields-beauty-in-the-ancient-indigenous-art-of-grass-weaving";

    const response = await handleWebExtract(makeExtractRequest({ url, html }));
    assert.equal(response.status, 200);
    const data = await response.json();

    assert.equal(data.title, "The Roots Weaver");
    assert.equal(data.content_type, "video");
    assert.equal(data.hero_video_provider, "vimeo");
    assert.equal(data.hero_video_duration_seconds, 750);
    assert.ok(data.hero_video_embed_url?.includes("player.vimeo.com/video/470078466"));
    assert.ok(data.hero_video_url?.includes("player.vimeo.com/video/470078466"));
    assert.ok(data.hero_video_poster_url?.includes("the-roots-weaver-landscape-1.jpg"));

    assert.ok(data.blocks.length >= 2, `Expected video block + editorial prose, got ${data.blocks.length}`);
    assert.equal(data.blocks[0].type, "video");
    assert.equal(data.blocks[0].block_type, "video");
    assert.ok(data.blocks[0].embed_url?.includes("player.vimeo.com/video/470078466"));
    assert.ok(data.blocks[0].poster?.includes("the-roots-weaver-landscape-1.jpg"));
    assert.ok(data.blocks[0].image_url?.includes("the-roots-weaver-landscape-1.jpg"));
    assert.equal(data.blocks[0].duration_seconds, 750);
    assert.equal(data.blocks[0].provider, "vimeo");

    // ZERO static cover block when hero video is present
    assert.equal(
      data.blocks.filter((b) => b.block_type === "cover").length,
      0,
      "Video hero page must NOT emit a static cover block"
    );

    // Quality signals must count video poster as visual media (no false extraction_image_drop)
    assert.ok(data.quality_signals.extracted_image_count >= 1);
    assert.equal(data.quality_signals.has_cover_image, true);
    assert.ok(data.quality_signals.image_retention_ratio > 0);

    // Discover classification: exclude video-only URLs from deep_reads and five_min_reads
    assert.equal(isVideoOnlyUrl(url), true);
    assert.equal(isVideoOnlyUrl("https://www.youtube.com/watch?v=abc123"), true);
    assert.equal(isVideoOnlyUrl("https://vimeo.com/470078466"), true);
    assert.equal(isVideoOnlyUrl("https://aeon.co/essays/how-maps-invented-modern-memory"), false);

    const nowIso = new Date().toISOString();
    const mkItem = (overrides) => ({
      id: overrides.id,
      canonical_url: overrides.url,
      title: overrides.title,
      summary: "Sample summary text.",
      author_name: "Staff",
      author_slug: "staff",
      source_slug: "aeon",
      source_name: "Aeon",
      source_domain: "aeon.co",
      cover_image_url: null,
      detected_language: "en",
      topics: ["culture"],
      reading_time_minutes: overrides.minutes,
      word_count: overrides.minutes * 225,
      published_at: nowIso,
      quality_weight: 0.98,
    });
    const catalog = [
      mkItem({ id: "vid-1", url, title: "The Roots Weaver", minutes: 14 }),
      mkItem({ id: "vid-2", url: "https://www.youtube.com/watch?v=shortfilm", title: "Short Film", minutes: 2 }),
      mkItem({ id: "vid-3", url: "https://vimeo.com/470078466", title: "Vimeo Doc", minutes: 3 }),
      mkItem({ id: "essay-1", url: "https://aeon.co/essays/long-essay-1", title: "Long Essay 1", minutes: 14 }),
      mkItem({ id: "essay-2", url: "https://worksinprogress.co/issue/long-2", title: "Long Essay 2", minutes: 16 }),
      mkItem({ id: "essay-3", url: "https://quantamagazine.org/long-3", title: "Long Essay 3", minutes: 12 }),
      mkItem({ id: "essay-4", url: "https://noemamag.com/long-4", title: "Long Essay 4", minutes: 15 }),
      mkItem({ id: "short-1", url: "https://simonwillison.net/short-1", title: "Short 1", minutes: 4 }),
      mkItem({ id: "short-2", url: "https://jvns.ca/short-2", title: "Short 2", minutes: 5 }),
      mkItem({ id: "short-3", url: "https://fs.blog/short-3", title: "Short 3", minutes: 5 }),
      mkItem({ id: "short-4", url: "https://marginalrevolution.com/short-4", title: "Short 4", minutes: 3 }),
    ];

    const deepReads = buildSectionItems("deep_reads", catalog, {
      nowMs: Date.now(),
      preferredTopics: new Set(),
      profile: null,
    });
    const fiveMinReads = buildSectionItems("five_min_reads", catalog, {
      nowMs: Date.now(),
      preferredTopics: new Set(),
      profile: null,
    });

    assert.equal(
      deepReads.some((entry) => isVideoOnlyUrl(entry.item.canonical_url)),
      false,
      "deep_reads must exclude video-only URLs"
    );
    assert.equal(
      fiveMinReads.some((entry) => isVideoOnlyUrl(entry.item.canonical_url)),
      false,
      "five_min_reads must exclude video-only URLs"
    );
  });

  it("Fixture 19 (CSS-in-JS detached lead <figure><picture> + watermarked og:image): promotes clean un-watermarked high-res cover with zero CSS-class or domain whitelists, and rejects hidden social-only cards", async () => {
    const guardianDcrLikeHtml = `<!doctype html>
      <html lang="en">
      <head>
        <meta charset="utf-8">
        <title>What are creators really selling? | Modern Magazine</title>
        <meta property="og:title" content="What are creators really selling?">
        <meta property="og:type" content="article">
        <meta property="og:image" content="https://cdn.example-news.org/img/media/fc36049038b01b422a04a8503af12536fe60e446/94_0_4018_3214/master/4018.jpg?width=1200&amp;height=630&amp;overlay-align=bottom%2Cleft&amp;overlay-base64=L2ltZy9vdmVybGF5LnBuZw&amp;s=abc">
      </head>
      <body>
        <main class="dcr-1989ovb">
          <div class="dcr-headline-slot"><h1>What are creators really selling?</h1></div>
          <div data-gu-name="media" class="dcr-9x8y7z">
            <figure id="img-1" class="dcr-figure-box">
              <picture>
                <source srcSet="https://cdn.example-news.org/img/media/fc36049038b01b422a04a8503af12536fe60e446/0_0_4018_3214/master/4018.jpg?width=1900&amp;dpr=1&amp;s=none 1900w, https://cdn.example-news.org/img/media/fc36049038b01b422a04a8503af12536fe60e446/0_0_4018_3214/master/4018.jpg?width=620&amp;dpr=1&amp;s=none 620w" type="image/jpeg">
                <img src="https://cdn.example-news.org/img/media/fc36049038b01b422a04a8503af12536fe60e446/0_0_4018_3214/master/4018.jpg?width=445&amp;dpr=1&amp;s=none" alt="Lead editorial photograph">
              </picture>
              <figcaption>Photograph by Jane Doe for Modern Magazine</figcaption>
            </figure>
          </div>
          <div data-gu-name="body" class="dcr-body-slot">
            <p>Long-form sociological reporting reveals that the highest earners on creator subscription platforms rely far more on conversational intimacy and community building than outsiders typically assume.</p>
            <p>Across three years of ethnographic interviews with dozens of creators, managers, and subscribers, patterns emerged that mirror hospitality and boutique service industries.</p>
            <figure class="dcr-inline-fig">
              <picture>
                <source srcset="https://cdn.example-news.org/img/media/6990bd77d3a8a99be904ba15e42d5d11bd4acd96/0_0_3214_4500/master/3214.jpg?width=1000&amp;dpr=1&amp;s=none 1000w" type="image/jpeg">
                <img src="https://cdn.example-news.org/img/media/6990bd77d3a8a99be904ba15e42d5d11bd4acd96/0_0_3214_4500/master/3214.jpg?width=120&amp;dpr=1&amp;s=none" alt="Inline studio portrait">
              </picture>
              <figcaption>Studio lighting setup</figcaption>
            </figure>
            <p>Subscribers repeatedly described returning for recurring check-ins, shared humor, and the feeling of personal recognition that mass social feeds rarely sustain over months.</p>
          </div>
        </main>
      </body>
      </html>`;

    const extracted = await extractArticleFromHtml(
      guardianDcrLikeHtml,
      "https://example-news.org/2026/dec/08/what-are-creators-really-selling"
    );

    const coverBlocks = extracted.blocks.filter((b) => b.block_type === "cover");
    const inlineImages = extracted.blocks.filter((b) => b.block_type === "image");

    assert.equal(coverBlocks.length, 1, "Detached CSS-in-JS lead <figure><picture> must be promoted to cover block");
    assert.equal(extracted.blocks[0].block_type, "cover", "Cover block must be placed at blocks[0]");
    assert.ok(
      coverBlocks[0].media_ref?.includes("width=1900"),
      `Cover must select highest-res <picture><source> URL instead of 445px fallback or watermarked og:image; got ${coverBlocks[0].media_ref}`
    );
    assert.equal(
      coverBlocks[0].media_ref?.includes("overlay-base64"),
      false,
      "Cover must prefer clean DOM photo over watermarked social og:image"
    );
    assert.equal(coverBlocks[0].plain_text, "Photograph by Jane Doe for Modern Magazine");
    assert.equal(
      extracted.blocks.some(
        (b) => b.block_type === "paragraph" && b.plain_text === "Photograph by Jane Doe for Modern Magazine"
      ),
      false,
      "Promoted cover <figcaption> must not also duplicate as a body paragraph"
    );
    assert.equal(inlineImages.length, 1, "Inline body photo must remain without duplicating the lead cover");
    assert.ok(
      inlineImages[0].media_ref?.includes("width=1000"),
      `Inline <picture><source> must pick high-res 1000w instead of tiny 120px fallback; got ${inlineImages[0].media_ref}`
    );

    // Hidden social-only og:image (not rendered inside article DOM) must NOT fabricate a cover block on ANY site
    const hiddenSocialCardHtml = `<!doctype html>
      <html>
      <head>
        <title>Plain Text Repository Notes</title>
        <meta property="og:image" content="https://opengraph.example-codehost.org/social-preview/repo-123.png">
      </head>
      <body>
        <article>
          <h1>Plain Text Repository Notes</h1>
          <p>This technical specification page contains pure text documentation without any editorial photographs rendered inside the article DOM.</p>
          <p>Even though a social share preview image exists in Open Graph metadata, readers should not see a synthetic repository badge stretched across the top of the article.</p>
          <p>Signal-driven DOM verification prevents this automatically without maintaining hardcoded domain lists.</p>
        </article>
      </body>
      </html>`;

    const plainExtracted = await extractArticleFromHtml(
      hiddenSocialCardHtml,
      "https://example-codehost.org/org/repo"
    );
    assert.equal(
      plainExtracted.blocks.filter((b) => b.block_type === "cover").length,
      0,
      "Hidden social-only og:image not rendered in DOM must not emit a cover block"
    );
  });

  it("Fixture 20 (ADR-0019 Defuddle primary + cross-CDN lead cover promotion + Tier-2 Readability fallback)", async () => {
    // Part A: Quanta-style multi-figure article where og:image is on a separate social CDN
    const multiFigureHtml = `<!doctype html>
      <html>
      <head>
        <title>How Space and Time Could Be a Quantum Error-Correcting Code</title>
        <meta property="og:title" content="How Space and Time Could Be a Quantum Error-Correcting Code">
        <meta property="og:image" content="https://social-cdn.example-science.org/cards/quantum-social-1200x630.jpg">
        <meta name="author" content="Natalie Wolchover">
      </head>
      <body>
        <main>
          <article>
            <h1>How Space and Time Could Be a Quantum Error-Correcting Code</h1>
            <figure class="lede-figure">
              <img src="https://media.example-science.org/uploads/QuantumError_2880x1220-Lede.jpg" alt="Holographic spacetime illustration" width="2880" height="1220">
              <figcaption>Spacetime geometry emerging from entangled quantum bits.</figcaption>
            </figure>
            <p>Physicists studying holography discovered a startling mathematical link between the geometry of space-time and the error-correcting codes that protect quantum computers from noise.</p>
            <p>In a holographic universe, the bulk interior behaves like logical qubits encoded redundantly across a lower-dimensional boundary of entangled particles.</p>
            <figure class="diagram-figure">
              <img src="https://media.example-science.org/uploads/holographic-tiling-diagram.png" alt="Hyperbolic Escher tiling diagram" width="1400" height="900">
              <figcaption>A hyperbolic tensor network tiling linking boundary regions to bulk points.</figcaption>
            </figure>
            <p>Even if part of the boundary is erased, operators deep inside the bulk can still be reconstructed from the remaining regions, mirroring threshold theorems in quantum error correction.</p>
            <figure class="diagram-figure">
              <img src="https://media.example-science.org/uploads/black-hole-entanglement-wedge.png" alt="Black hole entanglement wedge diagram" width="1400" height="900">
              <figcaption>Entanglement wedges chart which interior points each boundary arc can reconstruct.</figcaption>
            </figure>
            <p>Recent experiments and toy tensor models continue to sharpen how gravity itself may arise from quantum information dynamics.</p>
          </article>
        </main>
      </body>
      </html>`;

    const defuddleResult = await extractArticleFromHtml(
      multiFigureHtml,
      "https://example-science.org/articles/quantum-error-correcting-code"
    );
    assert.equal(defuddleResult.extractor_provider, "dom_defuddle");
    assert.equal(defuddleResult.blocks[0].block_type, "cover");
    assert.ok(
      defuddleResult.blocks[0].media_ref?.includes("QuantumError_2880x1220-Lede.jpg"),
      `Expected cross-CDN lede image promoted to cover, got ${defuddleResult.blocks[0].media_ref}`
    );
    const inlineImgs = defuddleResult.blocks.filter((b) => b.block_type === "image");
    assert.equal(inlineImgs.length, 2, "Both inline scientific diagrams must be preserved");
    assert.ok(inlineImgs.some((b) => b.media_ref?.includes("holographic-tiling-diagram.png")));
    assert.ok(inlineImgs.some((b) => b.media_ref?.includes("black-hole-entanglement-wedge.png")));

    // Part B: Static YouTube transcript fixture where Defuddle's built-in YouTube extractor yields
    // empty prose must fall back cleanly to Tier-2 @mozilla/readability without dropping text.
    const ytFallback = await extractArticleFromHtml(
      loadFixture("youtube-transcript.html"),
      "https://www.youtube.com/watch?v=dQw4w9WgXcQ"
    );
    assert.equal(ytFallback.extractor_provider, "dom_readability");
    assert.ok(ytFallback.blocks.filter((b) => b.block_type === "paragraph").length >= 3);
  });

  it("extracts first-party site_name and chromatic theme_color while skipping neutral white/dark chrome tags", async () => {
    const chromaticHtml = `<!doctype html>
      <html>
      <head>
        <title>Why Philosophy Still Matters</title>
        <meta property="og:site_name" content="Aeon">
        <meta name="theme-color" content="#ffffff">
        <meta name="theme-color" content="#9d120d">
        <link rel="mask-icon" href="/safari-pinned-tab.svg" color="#9D1D20">
      </head>
      <body>
        <article>
          <h1>Why Philosophy Still Matters</h1>
          <p>Long-form essays ask readers to slow down and interrogate their deepest background assumptions about meaning, evidence, and human flourishing across generations.</p>
          <p>Even in an era of rapid technological upheaval, clear conceptual analysis remains indispensable for framing the questions empirical science cannot settle alone.</p>
        </article>
      </body>
      </html>`;

    const chromatic = await extractArticleFromHtml(chromaticHtml, "https://aeon.co/essays/why-philosophy-still-matters");
    assert.equal(chromatic.site_name, "Aeon");
    assert.equal(chromatic.theme_color, "#9d120d");

    const neutralOnlyHtml = `<!doctype html>
      <html>
      <head>
        <title>Notes on Writing Systems</title>
        <meta property="og:site_name" content="Substack">
        <meta name="theme-color" content="#ffffff">
        <meta name="theme-color" content="#16171d">
      </head>
      <body>
        <article>
          <h1>Notes on Writing Systems</h1>
          <p>Independent publishing platforms commonly emit white or charcoal theme-color declarations for browser chrome that do not represent a chromatic brand accent.</p>
          <p>Filtering achromatic hex values lets clients fall back cleanly to pixel-extracted brand hues without painting washed-out gray mastheads.</p>
        </article>
      </body>
      </html>`;

    const neutral = await extractArticleFromHtml(neutralOnlyHtml, "https://example.substack.com/p/notes-on-writing-systems");
    assert.equal(neutral.site_name, "Substack");
    assert.equal(neutral.theme_color, null);
  });
});

it("Datawrapper editorial tables become safe links rather than iframe text", async () => {
  const paragraph = "This local fixture records how a community compared the two reporting periods. The observations cover several regions and explain why the totals differ across datasets.";
  const html = `<!doctype html><html><head><title>Regional totals</title></head><body><main><article>
    <h1>Regional totals</h1><p>Before the table. ${paragraph}</p>
    <iframe title="Regional totals [2026]" aria-label="Table" src="https://datawrapper.dwcdn.net/Example/2/" height="469"></iframe>
    <iframe title="Untrusted table" aria-label="Table" src="https://datawrapper.dwcdn.net.example.org/Example/2/"></iframe>
    <p>After the table. ${paragraph} <a href="/methodology">Read the methodology</a>.</p>
    <p>${paragraph}</p>
  </article></main></body></html>`;
  const result = await extractArticleFromHtml(html, "https://publisher.example/reports/2026");
  assert.ok(result.markdown_body.includes("https://datawrapper.dwcdn.net/Example/2/"));
  assert.match(result.markdown_body, /Regional totals/);
  assert.doesNotMatch(result.markdown_body, /iframe|dwcdn\.net\.example\.org/i);
  assert.ok(result.markdown_body.indexOf("Before the table") < result.markdown_body.indexOf("/Example/2/"));
  assert.ok(result.markdown_body.indexOf("/Example/2/") < result.markdown_body.indexOf("After the table"));
  assert.ok(result.markdown_body.includes("https://publisher.example/methodology"));
});

describe("Per-Article Factual Paywall Hardening & $0 Direct-Fetch False-Positive Fixes", () => {
  const makeParagraphs = (count) =>
    Array.from(
      { length: count },
      (_, i) =>
        `<p>Paragraph ${i + 1} examines urban transit infrastructure, energy policy, and regional rail engineering across coastal metropolitan corridors with verifiable empirical evidence and historical context.</p>`
    ).join("\n");

  it("unconditionally classifies primary-article JSON-LD isAccessibleForFree=false as paywall_preview (except authorized private capture)", async () => {
    const longHtml = `<!doctype html><html><head>
      <title>Deep Subscriber Essay</title>
      <script type="application/ld+json">{"@context":"https://schema.org","@type":"NewsArticle","isAccessibleForFree":false}</script>
    </head><body><article><h1>Deep Subscriber Essay</h1>${makeParagraphs(25)}</article></body></html>`;

    // Unauthenticated extraction MUST fail closed even with 600+ words and no teaser phrases
    const publicRes = await extractArticleFromHtml(longHtml, "https://subscriber-journal.example.org/essay");
    assert.equal(publicRes.access_state, "paywall_preview");
    assert.equal(publicRes.fallback_reason, "paywall_jsonld_declared");

    // Authorized private capture (Zone C) succeeds
    const privateRes = await extractArticleFromHtml(longHtml, "https://subscriber-journal.example.org/essay", false, true);
    assert.equal(privateRes.access_state, "public_full");

    // Direct classifyExtractedAccessState unit check
    const directDenied = classifyExtractedAccessState({
      blocks: publicRes.blocks,
      effectiveUrl: "https://subscriber-journal.example.org/essay",
      qualitySignals: publicRes.quality_signals,
      isAccessibleForFree: false,
    });
    assert.deepEqual(directDenied, {
      accessState: "paywall_preview",
      fallbackReason: "paywall_jsonld_declared",
    });
  });

  it("ignores <script> __NEXT_DATA__ and hidden elements when checking visible login/paywall prose (MUBI false positive)", async () => {
    const url = "https://mubi.com/en/notebook/posts/cinema-architecture-essay";
    const html = `<!doctype html><html><head><title>Cinema and Architecture</title></head><body>
      <script id="__NEXT_DATA__" type="application/json">{"props":{"i18n":{"authentication_required":"Please log in to continue","paywall":"Subscribe to continue reading"}}}</script>
      <div hidden>Sign in to continue reading this article</div>
      <div aria-hidden="true">Register to finish reading</div>
      <article><h1>Cinema and Architecture</h1>${makeParagraphs(16)}</article>
    </body></html>`;

    assert.notEqual(recoveryAccess(html, url).state, "blocked");
    const extracted = await extractArticleFromHtml(html, url, true);
    assert.equal(extracted.access_state, "public_full");
    assert.ok(extracted.quality_signals.word_count >= 300);
  });

  it("allows navbar/modal password forms alongside full article prose while still blocking real login walls (Quanta/HKFP/Paris Review)", () => {
    const url = "https://www.quantamagazine.org/how-prime-numbers-behave-20261223/";
    const navbarLoginHtml = `<!doctype html><html><head><title>Prime Numbers</title></head><body>
      <header><nav><form action="/login"><input type="email"><input type="password"></form></nav></header>
      <div class="account-modal"><form action="/signin"><input type="password"></form></div>
      <article><h1>Prime Numbers</h1>${makeParagraphs(16)}</article>
    </body></html>`;
    assert.notEqual(recoveryAccess(navbarLoginHtml, url).state, "blocked");

    // Real login wall inside <article> MUST stay blocked
    const inArticleWallHtml = `<!doctype html><html><head><title>Subscriber Story</title></head><body>
      <article><h1>Subscriber Story</h1><form action="/login"><input type="password"></form>${makeParagraphs(16)}</article>
    </body></html>`;
    assert.equal(recoveryAccess(inArticleWallHtml, url).state, "blocked");

    // Real login wall with absent/short article prose (< 200 words) MUST stay blocked
    const shortWallHtml = `<!doctype html><html><head><title>Login Wall</title></head><body>
      <div class="login-gate"><form action="/login"><input type="password"></form></div>
      <article><h1>Login Wall</h1><p>Only a short thirty word preview before members must log in.</p></article>
    </body></html>`;
    assert.equal(recoveryAccess(shortWallHtml, url).state, "blocked");
  });

  it("scopes isAccessibleForFree=false to primary Article JSON-LD (fixes The Intercept hasPart .emailwall while keeping article-level paywalls blocked)", async () => {
    const url = "https://theintercept.com/2026/12/23/public-investigation/";
    const interceptStyleHtml = `<!doctype html><html><head>
      <title>Public Investigation</title>
      <script type="application/ld+json">${JSON.stringify({
        "@context": "https://schema.org",
        "@graph": [
          {
            "@type": "NewsArticle",
            headline: "Public Investigation",
            hasPart: [{ "@type": "WebPageElement", isAccessibleForFree: false, cssSelector: ".emailwall" }],
          },
          { "@type": "WebPageElement", isAccessibleForFree: false, cssSelector: ".newsletter-popup" },
        ],
      })}</script>
    </head><body><article><h1>Public Investigation</h1>${makeParagraphs(18)}</article></body></html>`;

    assert.notEqual(recoveryAccess(interceptStyleHtml, url).state, "marked");
    const freeRes = await extractArticleFromHtml(interceptStyleHtml, url, true);
    assert.equal(freeRes.access_state, "public_full");

    // Genuine article-level paywall (e.g. NYBooks / Foreign Affairs / LRB / NatGeo) MUST remain strictly blocked
    const articlePaidHtml = `<!doctype html><html><head>
      <title>Subscriber Only Review</title>
      <script type="application/ld+json">${JSON.stringify({
        "@context": "https://schema.org",
        "@graph": [
          { "@type": "WebPage", isAccessibleForFree: true },
          { "@type": "NewsArticle", isAccessibleForFree: false, headline: "Subscriber Only Review" },
        ],
      })}</script>
    </head><body><article><h1>Subscriber Only Review</h1>${makeParagraphs(18)}</article></body></html>`;

    assert.equal(recoveryAccess(articlePaidHtml, url).state, "marked");
    await assert.rejects(extractArticleFromHtml(articlePaidHtml, url, true), /restricted_article/);
    const nonPublicRes = await extractArticleFromHtml(articlePaidHtml, url, false);
    assert.equal(nonPublicRes.access_state, "paywall_preview");
    assert.equal(nonPublicRes.fallback_reason, "paywall_jsonld_declared");
  });

  it("accepts valid same-publisher canonicals in recoveryAccess while rejecting cross-site, homepage, and login canonicals (Mongabay)", () => {
    const pageUrl = "https://news.mongabay.com/short-article/2026/12/amazon-biodiversity";
    const makeHtml = (canonical) =>
      `<!doctype html><html><head><title>Amazon Biodiversity</title><link rel="canonical" href="${canonical}"></head><body><article><h1>Amazon Biodiversity</h1>${makeParagraphs(14)}</article></body></html>`;

    assert.notEqual(
      recoveryAccess(makeHtml("https://news.mongabay.com/short-article/amazon-biodiversity/"), pageUrl).state,
      "blocked"
    );
    assert.notEqual(
      recoveryAccess(makeHtml("https://edition.cnn.com/2026/12/23/world/story"), "https://www.cnn.com/2026/12/23/world/story").state,
      "blocked"
    );
    for (const badCanonical of [
      "https://external.example.org/short-article/amazon-biodiversity/",
      "https://news.mongabay.com/",
      "https://news.mongabay.com/login",
      "https://news.mongabay.com/short-article/amazon-biodiversity?token=secret",
      "http://news.mongabay.com/short-article/amazon-biodiversity/",
    ]) {
      assert.equal(recoveryAccess(makeHtml(badCanonical), pageUrl).state, "blocked", badCanonical);
    }
  });

  it("uses 0.75 wordCount ratio for >=500w free essays and emits PublicArticleShortfall without requiring explicit isAccessibleForFree=true (Balkan Insight)", async () => {
    const url = "https://balkaninsight.com/2026/12/23/regional-analysis/";
    // ~550 words extracted against declaredWordCount=700 (~78.6% >= 75%) with omitted isAccessibleForFree -> passes!
    const html78 = `<!doctype html><html><head>
      <title>Regional Analysis</title>
      <script type="application/ld+json">{"@type":"NewsArticle","wordCount":700}</script>
    </head><body><article><h1>Regional Analysis</h1>${makeParagraphs(24)}</article></body></html>`;
    const okRes = await extractArticleFromHtml(html78, url, true);
    assert.equal(okRes.access_state, "public_full");
    assert.ok(okRes.quality_signals.word_count >= 500);

    // ~550 words against declaredWordCount=1100 (~50% < 75%) with omitted isAccessibleForFree -> PublicArticleShortfall!
    const html50 = `<!doctype html><html><head>
      <title>Regional Analysis</title>
      <script type="application/ld+json">{"@type":"NewsArticle","wordCount":1100}</script>
    </head><body><article><h1>Regional Analysis</h1>${makeParagraphs(24)}</article></body></html>`;
    await assert.rejects(
      extractArticleFromHtml(html50, url, true),
      (err) => err instanceof PublicArticleShortfall && err.expectedWords === 1100
    );

    // 30% teaser (~300w of 1000w) still rejected
    const html30 = `<!doctype html><html><head>
      <title>Regional Analysis</title>
      <script type="application/ld+json">{"@type":"NewsArticle","wordCount":1000}</script>
    </head><body><article><h1>Regional Analysis</h1>${makeParagraphs(12)}</article></body></html>`;
    await assert.rejects(extractArticleFromHtml(html30, url, true), /incomplete_article/);
  });

  it("canary paywall check passes on factual 401/403 paywall handoff and fails if full article leaks", async () => {
    const originalFetch = globalThis.fetch;
    globalThis.fetch = async (input, init) => {
      const target = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
      if (init?.method === "HEAD") {
        return new Response(null, { status: 200 });
      }
      if (target.includes("wsj.com")) {
        return new Response("DataDome Challenge", { status: 401, headers: { "Content-Type": "text/html" } });
      }
      if (target.includes("paulgraham.com") || target.includes("theguardian.com")) {
        return new Response(
          `<!doctype html><html><head><title>Open Essay</title><meta property="og:image" content="https://cdn.example.org/cover.jpg"></head><body><article><h1>Open Essay</h1>${makeParagraphs(26)}</article></body></html>`,
          { status: 200, headers: { "Content-Type": "text/html" } }
        );
      }
      return new Response(null, { status: 404 });
    };
    try {
      const report = await runSyntheticCanary({});
      const paywallCheck = report.checks.find((c) => c.id === "non_allowlisted_paywall");
      assert.ok(paywallCheck, "Expected paywall canary check");
      assert.equal(paywallCheck.passed, true, paywallCheck.failure_reason);
      assert.equal(paywallCheck.http_status, 200);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("fails closed on WebPage/CreativeWork/mainEntity JSON-LD isAccessibleForFree=false and >220w metered paywall banners", async () => {
    const url = "https://www.theatlantic.com/ideas/archive/2026/12/paid-feature/123456/";
    for (const [label, jsonLd] of [
      ["WebPage paid", { "@type": "WebPage", isAccessibleForFree: false }],
      ["CreativeWork paid", { "@type": "CreativeWork", isAccessibleForFree: false }],
      [
        "@graph WebPage paid + NewsArticle",
        { "@graph": [{ "@type": "WebPage", isAccessibleForFree: false }, { "@type": "NewsArticle", headline: "Story" }] },
      ],
      [
        "WebPage mainEntity NewsArticle paid",
        { "@type": "WebPage", mainEntity: { "@type": "NewsArticle", isAccessibleForFree: false } },
      ],
    ]) {
      const paidHtml = `<!doctype html><html><head><title>Paid Story</title>
        <script type="application/ld+json">${JSON.stringify(jsonLd)}</script>
      </head><body><article><h1>Paid Story</h1>${makeParagraphs(18)}</article></body></html>`;
      assert.equal(recoveryAccess(paidHtml, url).state, "marked", label);
      await assert.rejects(extractArticleFromHtml(paidHtml, url, true), /restricted_article/, label);
      const res = await extractArticleFromHtml(paidHtml, url, false);
      assert.equal(res.access_state, "paywall_preview", label);
      assert.equal(res.fallback_reason, "paywall_jsonld_declared", label);
    }

    // ~290-word metered preview with explicit .paywall-banner or multi-word publisher paywall CTA fails closed even at >220w
    for (const [label, gateHtml] of [
      ["Atlantic banner", '<div class="paywall-banner"><p>Subscribe to The Atlantic to continue reading.</p></div>'],
      ["Unlock banner", '<div class="paywall-banner"><p>Unlock this full article.</p></div>'],
      ["Subscribers only banner", '<div class="paywall-banner"><p>Subscribers only.</p></div>'],
      ["Atlantic full article banner", '<div class="paywall-banner"><p>Subscribe to The Atlantic to read the full article.</p></div>'],
      ["NYT 5-word banner", '<div class="paywall-banner"><p>Subscribe to The New York Times to continue reading.</p></div>'],
      ["NYT CSS-module gate", '<div class="metered-gate"><p>Subscribe to The New York Times to continue reading.</p></div>'],
      ["Globe & Mail CSS-module gate", '<div class="metered-gate"><p>Subscribe to The Globe and Mail to continue reading.</p></div>'],
      ["SCMP CSS-module gate", '<div class="metered-gate"><p>Subscribe to South China Morning Post to continue reading.</p></div>'],
      ["Unlock without banner", '<div class="meter-gate-xyz"><p>Unlock this full article.</p></div>'],
      ["Subscribers only without banner", '<div class="meter-gate-xyz"><p>Subscribers only.</p></div>'],
      ["Sign in to continue without banner", '<div class="meter-gate-xyz"><p>Sign in to continue.</p></div>'],
      ["Log in to read without banner", '<div class="meter-gate-xyz"><p>Log in to read.</p></div>'],
      ["Register to read without banner", '<div class="meter-gate-xyz"><p>Register to read.</p></div>'],
    ]) {
      const meteredPreviewHtml = `<!doctype html><html><head><title>Paid Feature</title></head><body>
        <article><h1>Paid Feature</h1>${makeParagraphs(12)}</article>
        ${gateHtml}
      </body></html>`;
      await assert.rejects(extractArticleFromHtml(meteredPreviewHtml, url, true), /restricted_article/, label);
      const nonPublicRes = await extractArticleFromHtml(meteredPreviewHtml, url, false);
      assert.equal(nonPublicRes.access_state, "paywall_preview", label);
      assert.equal(nonPublicRes.fallback_reason, "paywall_teaser_detected", label);
    }

    // Benign footer newsletter copy stays public_full in both modes
    const freeNewsletterHtml = `<!doctype html><html><head><title>Free Essay</title></head><body>
      <article><h1>Free Essay</h1>${makeParagraphs(14)}</article>
      <footer><p>Subscribe to our free weekly newsletter for curated reading recommendations.</p></footer>
    </body></html>`;
    assert.equal((await extractArticleFromHtml(freeNewsletterHtml, url, true)).access_state, "public_full");
    assert.equal((await extractArticleFromHtml(freeNewsletterHtml, url, false)).access_state, "public_full");

    // Multi-segment /section/world/economy canonical is rejected in recoveryAccess
    const badSectionCanonicalHtml = `<!doctype html><html><head><title>Economy Report</title>
      <link rel="canonical" href="https://www.example.com/section/world/economy">
    </head><body><article><h1>Economy Report</h1>${makeParagraphs(14)}</article></body></html>`;
    assert.equal(
      recoveryAccess(badSectionCanonicalHtml, "https://www.example.com/2026/05/world-economy-report").state,
      "blocked",
    );
  });

  it("preserves Zone C authorized captures and fails closed on microdata/meta paid declarations & visible paywall banners (#55)", async () => {
    const url = "https://www.nytimes.com/2026/12/23/business/subscriber-feature.html";

    // Zone C (>220w) carrying JSON-LD isAccessibleForFree:false + "Already a subscriber? Manage your account." MUST NOT demote
    const zoneCLongHtml = `<!doctype html><html><head><title>Subscriber Feature</title>
      <script type="application/ld+json">{"@type":"NewsArticle","isAccessibleForFree":false}</script>
    </head><body><article><h1>Subscriber Feature</h1>${makeParagraphs(14)}<p>Already a subscriber? Manage your account.</p></article></body></html>`;
    const zoneCLong = await extractArticleFromHtml(zoneCLongHtml, url, false, true);
    assert.equal(zoneCLong.access_state, "public_full");

    // Zone C (<220w) subscriber brief with residual .paywall-banner MUST NOT demote to paywall_preview
    const zoneCBriefHtml = `<!doctype html><html><head><title>Subscriber Brief</title></head><body>
      <article><h1>Subscriber Brief</h1>${makeParagraphs(4)}</article>
      <div class="paywall-banner"><p>Subscribe to continue.</p></div>
    </body></html>`;
    const zoneCBrief = await extractArticleFromHtml(zoneCBriefHtml, url, false, true);
    assert.notEqual(zoneCBrief.access_state, "paywall_preview");

    // Schema.org Microdata itemprop="isAccessibleForFree" content="false" on >220w unauthenticated page fails closed
    const microdataPaidHtml = `<!doctype html><html><head><title>Microdata Paid</title>
      <meta itemprop="isAccessibleForFree" content="false">
    </head><body><article><h1>Microdata Paid</h1>${makeParagraphs(14)}</article></body></html>`;
    await assert.rejects(extractArticleFromHtml(microdataPaidHtml, url, true, false), /restricted_article/);
    const microdataUnauth = await extractArticleFromHtml(microdataPaidHtml, url, false, false);
    assert.equal(microdataUnauth.access_state, "paywall_preview");
    assert.equal(microdataUnauth.fallback_reason, "paywall_jsonld_declared");
    assert.equal((await extractArticleFromHtml(microdataPaidHtml, url, false, true)).access_state, "public_full");

    // Explicit paid access/tier meta tags on >220w unauthenticated page fail closed without teaser copy
    for (const [label, metaTag] of [
      ["article:access=subscriber", '<meta name="article:access" content="subscriber">'],
      ["article:access=paid", '<meta name="article:access" content="paid">'],
      ["article:content_tier=locked", '<meta property="article:content_tier" content="locked">'],
    ]) {
      const metaPaidHtml = `<!doctype html><html><head><title>Meta Paid</title>${metaTag}</head>
        <body><article><h1>Meta Paid</h1>${makeParagraphs(14)}</article></body></html>`;
      await assert.rejects(extractArticleFromHtml(metaPaidHtml, url, true, false), /restricted_article/, label);
      const res = await extractArticleFromHtml(metaPaidHtml, url, false, false);
      assert.equal(res.access_state, "paywall_preview", label);
      assert.equal(res.fallback_reason, "publisher_paid_metadata", label);
      assert.equal((await extractArticleFromHtml(metaPaidHtml, url, false, true)).access_state, "public_full", label);
    }

    // Visible .paywall-banner with "Subscribe to continue." (no "reading") fails closed on >220w; hidden template stays public_full
    const bannerOnlyHtml = `<!doctype html><html><head><title>Banner Only</title></head><body>
      <article><h1>Banner Only</h1>${makeParagraphs(14)}</article>
      <div class="paywall-banner"><p>Subscribe to continue.</p></div>
    </body></html>`;
    const bannerRes = await extractArticleFromHtml(bannerOnlyHtml, url, false, false);
    assert.equal(bannerRes.access_state, "paywall_preview");
    assert.equal(bannerRes.fallback_reason, "paywall_teaser_detected");

    const hiddenBannerHtml = `<!doctype html><html><head><title>Hidden Template</title></head><body>
      <article><h1>Hidden Template</h1>${makeParagraphs(14)}</article>
      <template><div class="paywall-banner"><p>Subscribe to continue reading.</p></div></template>
    </body></html>`;
    assert.equal((await extractArticleFromHtml(hiddenBannerHtml, url, false, false)).access_state, "public_full");
  });

  it("preserves factual paywall_preview across Firecrawl/Browser/Exa fallback waterfall and classifies fallback markdown teasers (#59)", async () => {
    const originalFetch = globalThis.fetch;
    const targetUrl = "https://www.bloomberg.com/news/articles/2026-12-23/markets-paywall-test";
    const localFirecrawlUrl = "http://firecrawl.internal:3002";
    const browserRunUrl = "https://browser-run.internal/render";
    const makeTrackingBucket = () => {
      const puts = [];
      return {
        puts,
        bucket: {
          async get() {
            return null;
          },
          async put(key, value) {
            puts.push({ key, value });
          },
        },
      };
    };

    try {
      // (a) Stage 1 HTTP 403 -> Firecrawl Local returns paywall HTML + longer teaser markdown.
      // MUST return paywall_preview from HTML without falling through to markdown or Stage 2b/3 or R2 caching.
      let browserCalls = 0;
      let exaCalls = 0;
      const bucketA = makeTrackingBucket();
      globalThis.fetch = async (input) => {
        const reqUrl = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (reqUrl === targetUrl) {
          return new Response("Forbidden", { status: 403 });
        }
        if (reqUrl === `${localFirecrawlUrl}/v2/scrape`) {
          return Response.json({
            success: true,
            data: {
              html: `<!doctype html><html><head><title>Markets Paywall</title>
                <script type="application/ld+json">{"@type":"NewsArticle","isAccessibleForFree":false}</script>
              </head><body><article><h1>Markets Paywall</h1><p>Short opening teaser paragraph about global bond yields.</p></article>
                <div class="paywall-banner"><p>Subscribe to Bloomberg to continue reading.</p></div>
              </body></html>`,
              markdown: [
                "# Markets Paywall",
                "",
                "Short opening teaser paragraph about global bond yields and liquidity shifts across major financial hubs.",
                "",
                "Additional teaser summary text that is slightly longer than the HTML excerpt so markdown would win on char count if not stopped.",
                "",
                "Institutional investors are watching central bank announcements carefully across Frankfurt, London, and Tokyo.",
              ].join("\n"),
              metadata: {
                title: "Markets Paywall",
                sourceURL: targetUrl,
              },
            },
          });
        }
        if (reqUrl === browserRunUrl) {
          browserCalls += 1;
          return new Response("<html><body>should not be called</body></html>", { status: 200 });
        }
        if (reqUrl === "https://api.exa.ai/contents") {
          exaCalls += 1;
          return Response.json({ results: [] });
        }
        throw new Error(`Unexpected fetch URL in (a): ${reqUrl}`);
      };

      const respA = await handleWebExtract(makeExtractRequest({ url: targetUrl }), {
        FIRECRAWL_LOCAL_URL: localFirecrawlUrl,
        CF_BROWSER_RUN_URL: browserRunUrl,
        EXA_API_KEY: "test-exa-key",
        ALLOW_PAID_EXTRACTION_FALLBACK: "true",
        CONTENT_BUCKET: bucketA.bucket,
      });
      assert.equal(respA.status, 200);
      const dataA = await respA.json();
      assert.equal(dataA.access_state, "paywall_preview");
      assert.equal(dataA.extractor_provider, "firecrawl_local");
      assert.equal(browserCalls, 0, "Stage 2b Browser Run must not run after Firecrawl Local paywall_preview");
      assert.equal(exaCalls, 0, "Stage 3 Exa must not run after Firecrawl Local paywall_preview");
      assert.equal(
        bucketA.puts.filter((p) => p.key.startsWith("cache/extract/")).length,
        0,
        "paywall_preview must never be written to public extract R2 cache"
      );

      // (b) Stage 1 HTTP 403 -> Stage 2b CF Browser Run returns thin paywall_preview HTML ->
      // Stage 3 Exa (with ALLOW_PAID_EXTRACTION_FALLBACK=true) MUST NOT be called or overwrite paywall_preview.
      exaCalls = 0;
      const bucketB = makeTrackingBucket();
      globalThis.fetch = async (input) => {
        const reqUrl = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (reqUrl === targetUrl) {
          return new Response("Forbidden", { status: 403 });
        }
        if (reqUrl === browserRunUrl) {
          return new Response(
            `<!doctype html><html><head><title>Locked Feature</title>
              <script type="application/ld+json">{"@type":"NewsArticle","isAccessibleForFree":false}</script>
            </head><body><article><h1>Locked Feature</h1><p>Brief subscriber preview lead paragraph.</p></article></body></html>`,
            { status: 200, headers: { "Content-Type": "text/html" } }
          );
        }
        if (reqUrl === "https://api.exa.ai/contents") {
          exaCalls += 1;
          return Response.json({
            results: [
              {
                url: targetUrl,
                title: "Locked Feature",
                text: "Paragraph one of cached Exa text.\n\nParagraph two of cached Exa text.\n\nParagraph three of cached Exa text that would overwrite paywall_preview if Stage 3 ran.",
              },
            ],
          });
        }
        throw new Error(`Unexpected fetch URL in (b): ${reqUrl}`);
      };

      const respB = await handleWebExtract(makeExtractRequest({ url: targetUrl }), {
        CF_BROWSER_RUN_URL: browserRunUrl,
        EXA_API_KEY: "test-exa-key",
        ALLOW_PAID_EXTRACTION_FALLBACK: "true",
        CONTENT_BUCKET: bucketB.bucket,
      });
      assert.equal(respB.status, 200);
      const dataB = await respB.json();
      assert.equal(dataB.access_state, "paywall_preview");
      assert.equal(dataB.fallback_reason, "paywall_jsonld_declared");
      assert.equal(dataB.extractor_provider, "cf_browser_run");
      assert.equal(exaCalls, 0, "Stage 3 Exa must halt once Stage 2b returns paywall_preview");
      assert.equal(bucketB.puts.filter((p) => p.key.startsWith("cache/extract/")).length, 0);

      // (c) Stage 1 HTTP 403 -> Fallback markdown-only paywall teaser MUST classify as paywall_preview
      const bucketC = makeTrackingBucket();
      globalThis.fetch = async (input) => {
        const reqUrl = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
        if (reqUrl === targetUrl) {
          return new Response("Forbidden", { status: 403 });
        }
        if (reqUrl === `${localFirecrawlUrl}/v2/scrape`) {
          return Response.json({
            success: true,
            data: {
              markdown: [
                "# Paid Story",
                "",
                "Macroeconomic shifts across global trade corridors are reshaping sovereign debt issuance and long-term industrial investment.",
                "",
                "Policymakers in Europe and Asia face difficult trade-offs between fiscal restraint and supply-chain resilience over the coming decade.",
                "",
                "Subscribe to The New York Times to continue reading.",
              ].join("\n"),
              metadata: {
                title: "Paid Story",
                sourceURL: targetUrl,
              },
            },
          });
        }
        throw new Error(`Unexpected fetch URL in (c): ${reqUrl}`);
      };

      const respC = await handleWebExtract(makeExtractRequest({ url: targetUrl }), {
        FIRECRAWL_LOCAL_URL: localFirecrawlUrl,
        CONTENT_BUCKET: bucketC.bucket,
      });
      assert.equal(respC.status, 200);
      const dataC = await respC.json();
      assert.equal(dataC.access_state, "paywall_preview");
      assert.equal(dataC.fallback_reason, "paywall_teaser_detected");
      assert.equal(dataC.extractor_provider, "firecrawl_local");
      assert.equal(bucketC.puts.filter((p) => p.key.startsWith("cache/extract/")).length, 0);

      // (d) Inert <template> microdata/meta tags stay public_full; padded content=" false " fails closed (#63)
      const templateMetaHtml = `<!doctype html><html><head><title>Inert Template Meta</title></head><body>
        <article><h1>Inert Template Meta</h1>${makeParagraphs(14)}</article>
        <template>
          <meta itemprop="isAccessibleForFree" content="false">
          <meta name="article:access" content="paid">
        </template>
      </body></html>`;
      assert.equal((await extractArticleFromHtml(templateMetaHtml, targetUrl, false, false)).access_state, "public_full");
      assert.equal((await extractArticleFromHtml(templateMetaHtml, targetUrl, true, false)).access_state, "public_full");

      const paddedMicrodataHtml = `<!doctype html><html><head><title>Padded Microdata</title>
        <meta itemprop="isAccessibleForFree" content=" false ">
      </head><body><article><h1>Padded Microdata</h1>${makeParagraphs(14)}</article></body></html>`;
      await assert.rejects(extractArticleFromHtml(paddedMicrodataHtml, targetUrl, true, false), /restricted_article/);
      assert.equal((await extractArticleFromHtml(paddedMicrodataHtml, targetUrl, false, false)).access_state, "paywall_preview");
    } finally {
      globalThis.fetch = originalFetch;
    }
  });
});
