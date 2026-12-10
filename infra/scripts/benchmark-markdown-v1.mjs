#!/usr/bin/env node
/**
 * ReaderPod #33 Reproducible Benchmark & Loss Matrix:
 * Baseline A (Canonical JSON v1 payload) vs. Target B (markdown_v1 + minimal sidecar)
 * across:
 *   1) All HTML fixtures in infra/workers/__tests__/fixtures/ (incl. rich-technical-essay & sspai)
 *   2) Content G (#38) RSS/Atom/JSON Feed fixtures (feedsmith -> htmlToCanonicalMarkdown)
 *   3) Content G (#38) Sanitized Newsletter MIME/HTML digest (PostalMime + Gmail parity)
 *   4) Realistic 140-block multilingual long-form essay workload
 *
 * Usage:
 *   cd infra && node --import ./workers/__tests__/ts-loader.mjs ./scripts/benchmark-markdown-v1.mjs
 */

import fs from "node:fs";
import path from "node:path";
import zlib from "node:zlib";
import { fileURLToPath } from "node:url";

import { extractArticleFromHtml } from "../workers/extract.ts";
import {
  htmlToCanonicalMarkdown,
  parseMarkdownToCanonicalDocument,
} from "../workers/markdown-content.ts";
import { parseCanonicalFeed } from "../workers/feed-parser.ts";
import {
  extractGmailStructuredBodies,
  normalizeNewsletterDocument,
  parseRawEmailWithPostalMime,
} from "../workers/newsletter-parser.ts";
import { buildFolioMarkdownContext } from "../workers/index.ts";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const FIXTURES_DIR = path.resolve(__dirname, "../workers/__tests__/fixtures");
const REPO_ROOT = path.resolve(__dirname, "../..");

const FIXTURE_URLS = {
  "aeon-essay.html": "https://aeon.co/essays/how-maps-invented-modern-memory",
  "aeon-video.html": "https://aeon.co/videos/dexterity-yields-beauty-in-the-ancient-indigenous-art-of-grass-weaving",
  "apple-news-wsj-interstitial.html": "https://apple.news/A1234567890",
  "ft-paywall.html": "https://www.ft.com/content/12345678-sample-article",
  "gbk-chinese-article.html": "https://legacy-tech.cn/articles/gbk-typography.html",
  "guardian-illustrated.html": "https://www.theguardian.com/lifeandstyle/2020/sep/04/oliver-burkemans-last-column",
  "malformed-html.html": "https://indie-blog.example.org/broken-markup",
  "medium-article.html": "https://medium.com/@elena/designing-calm-typography-for-bilingual-readers",
  "nyt-longform.html": "https://www.nytimes.com/2026/04/05/us/politics/elizabeth-warren-trump.html",
  "paywalled-preview.html": "https://www.bloomberg.com/news/articles/2026-05-01/sovereign-ai-cloud-race",
  "personal-blog-essay.html": "https://www.oliverburkeman.com/river",
  "rich-technical-essay.html": "https://systemscraft.example.org/articles/canonical-markdown",
  "shift-jis-japanese-article.html": "https://jp-typography.example.jp/articles/digital-reading.html",
  "sspai-apple-at-work.html": "https://sspai.com/post/120244",
  "substack-newsletter.html": "https://stratechery.substack.com/p/second-wave-edge-compute",
  "wechat-official-account.html": "https://mp.weixin.qq.com/s/test-article-2026",
  "wsj-paywall.html": "https://www.wsj.com/markets/bonds/sample-rate-decision",
  "x-thread.html": "https://x.com/karpathy/status/192837465001",
  "youtube-transcript.html": "https://www.youtube.com/watch?v=swift6demo26",
};

const NEWSLETTER_DIGEST_HTML = `<!DOCTYPE html>
<html>
<head><style>.preheader{display:none!important;}</style></head>
<body>
  <div class="preheader" style="display:none;font-size:0;max-height:0;overflow:hidden;">Hidden inbox preheader noise that must not leak into reading time</div>
  <img src="https://track.example.com/open?id=abc123" width="1" height="1" alt="" />
  <table role="presentation" width="100%">
    <tr>
      <td>
        <p><a href="https://digest.example.com/view">View this email in your browser</a></p>
        <h2>Morning Markets &amp; AI Digest</h2>
        <p>Cloud infrastructure spending accelerated to $1.4B in Q4. Read the <a href="https://research.example.com/reports/q4-cloud?digest_id=q4_cloud_report_2026_ref&amp;ref=digest">Q4 Cloud Report</a> for the full breakdown, and see <a href="https://benchmarks.example.com/v8-isolates?utm_source=newsletter&amp;sig=9988">Isolate Latency Notes</a>.</p>
        <table>
          <thead>
            <tr><th>Metric</th><th>Q3</th><th>Q4</th></tr>
          </thead>
          <tbody>
            <tr><td>Global Revenue</td><td>$1.1B</td><td>$1.4B</td></tr>
            <tr><td>Active Readers</td><td>420K</td><td>585K</td></tr>
          </tbody>
        </table>
        <ul>
          <li><strong>Edge Workers</strong>: Sub-10ms p95 cold start across regions.</li>
          <li><em>Storage</em>: Immutable Markdown artifacts with deterministic locators.</li>
        </ul>
        <figure>
          <img src="https://cdn.example.com/charts/q4-growth.png" width="640" height="360" alt="Q4 Growth Chart" />
          <figcaption>Quarterly infrastructure growth trend.</figcaption>
        </figure>
        <p>You are receiving this email because you subscribed to Morning Digest. Click here to unsubscribe.</p>
      </td>
    </tr>
  </table>
</body>
</html>`;

const NEWSLETTER_DIGEST_PLAIN = `Morning Markets & AI Digest

Cloud infrastructure spending accelerated to $1.4B in Q4. Read the Q4 Cloud Report (https://research.example.com/reports/q4-cloud?digest_id=q4_cloud_report_2026_ref&ref=digest) for the full breakdown.

Unsubscribe at any time.`;

function byteLen(str) {
  return Buffer.byteLength(str, "utf8");
}

function gzipLen(str) {
  return zlib.gzipSync(Buffer.from(str, "utf8"), { level: 6 }).byteLength;
}

function toBase64Url(input) {
  return Buffer.from(input, "utf8")
    .toString("base64")
    .replace(/\+/g, "-")
    .replace(/\//g, "_")
    .replace(/=+$/, "");
}

/**
 * Deterministic tokenizer estimate (~4 chars/token for Latin, ~1.5 chars/token for CJK).
 */
function estimateLlmTokens(text) {
  const cjkCount = (text.match(/[\u3000-\u30ff\u3400-\u4dbf\u4e00-\u9fff\uac00-\ud7af]/g) || []).length;
  const nonCjkLen = Math.max(0, text.length - cjkCount);
  return Math.ceil(nonCjkLen / 4 + cjkCount / 1.5);
}

function pctDelta(before, after) {
  if (before === 0) return 0;
  return Number((((after - before) / before) * 100).toFixed(2));
}

function measureMarkdownDocMetrics({ markdownBody, sidecar, blocks, baseUrl, parseIterations }) {
  const baselineV1Payload = JSON.stringify({
    schema_version: 1,
    blocks: blocks.map((b) => ({
      locator_id: b.locator_id,
      position: b.position,
      block_type: b.block_type,
      level: b.level,
      plain_text: b.plain_text,
      media_ref: b.media_ref,
    })),
  });

  const sidecarJson = JSON.stringify(sidecar);
  const targetCombinedRawBytes = byteLen(markdownBody) + byteLen(sidecarJson);
  const targetCombinedGzipBytes = gzipLen(markdownBody) + gzipLen(sidecarJson);
  const targetEnvelopeJson = JSON.stringify({ markdown_body: markdownBody, sidecar });
  const targetEnvelopeGzipBytes = gzipLen(targetEnvelopeJson);

  const warmed = parseMarkdownToCanonicalDocument(markdownBody, sidecar, { baseUrl });
  const parseStart = performance.now();
  for (let iter = 0; iter < parseIterations; iter += 1) {
    parseMarkdownToCanonicalDocument(markdownBody, sidecar, { baseUrl });
  }
  const avgParseMs = Number(((performance.now() - parseStart) / parseIterations).toFixed(3));

  const baselineAiContext = JSON.stringify(
    blocks
      .filter((b) => b.plain_text.trim().length > 0)
      .slice(0, 30)
      .map((b) => ({ locator_id: b.locator_id, text: b.plain_text.slice(0, 700) }))
  );
  const targetAiContext = buildFolioMarkdownContext(
    warmed.blocks.filter((b) => b.block_type !== "divider" && b.plain_text.trim().length > 0).slice(0, 30)
  );

  const baselineTokens = estimateLlmTokens(baselineAiContext);
  const targetTokens = estimateLlmTokens(targetAiContext);

  const targetLinks = warmed.blocks.reduce(
    (sum, b) => sum + b.rich_spans.filter((s) => s.kind === "link").length,
    0
  );
  const targetInlineStyles = warmed.blocks.reduce(
    (sum, b) => sum + b.rich_spans.filter((s) => s.kind !== "link").length,
    0
  );
  const bodyImagesRetained = warmed.blocks.filter(
    (b) => b.block_type === "image" || b.block_type === "cover" || (b.block_type === "video" && Boolean(b.media_ref))
  ).length;
  const headingsRetained = warmed.blocks.filter((b) => b.block_type === "heading").length;
  const codeRetained = warmed.blocks.filter((b) => b.block_type === "code").length;
  const tablesRetained = warmed.blocks.filter((b) => b.block_type === "table").length;
  const locatorParityOk =
    warmed.blocks.length === blocks.length &&
    warmed.blocks.every((b, idx) => b.locator_id === blocks[idx].locator_id);
  const sidecarHasNoPlainText = (sidecar.blocks || []).every(
    (sb) => !Object.prototype.hasOwnProperty.call(sb, "plain_text")
  );

  return {
    warmed,
    avgParseMs,
    baseline_json_v1: {
      raw_bytes: byteLen(baselineV1Payload),
      gzip_bytes: gzipLen(baselineV1Payload),
      ai_context_tokens: baselineTokens,
    },
    target_markdown_v1: {
      markdown_raw_bytes: byteLen(markdownBody),
      markdown_gzip_bytes: gzipLen(markdownBody),
      sidecar_raw_bytes: byteLen(sidecarJson),
      sidecar_gzip_bytes: gzipLen(sidecarJson),
      combined_raw_bytes: targetCombinedRawBytes,
      combined_gzip_bytes: targetCombinedGzipBytes,
      single_envelope_gzip_bytes: targetEnvelopeGzipBytes,
      ai_context_tokens: targetTokens,
    },
    deltas_pct: {
      markdown_only_raw_vs_v1_json: pctDelta(byteLen(baselineV1Payload), byteLen(markdownBody)),
      markdown_only_gzip_vs_v1_json: pctDelta(gzipLen(baselineV1Payload), gzipLen(markdownBody)),
      combined_raw_vs_v1_json: pctDelta(byteLen(baselineV1Payload), targetCombinedRawBytes),
      combined_gzip_vs_v1_json: pctDelta(gzipLen(baselineV1Payload), targetCombinedGzipBytes),
      single_envelope_gzip_vs_v1_json: pctDelta(gzipLen(baselineV1Payload), targetEnvelopeGzipBytes),
      ai_context_tokens: pctDelta(baselineTokens, targetTokens),
    },
    retention: {
      body_images_retained: bodyImagesRetained,
      headings_retained: headingsRetained,
      baseline_links_retained: 0,
      target_links_retained: targetLinks,
      target_inline_styles_retained: targetInlineStyles,
      code_blocks_retained: codeRetained,
      tables_retained: tablesRetained,
      locator_parity_ok: locatorParityOk,
      sidecar_no_duplicate_prose: sidecarHasNoPlainText,
    },
  };
}

function build140BlockLongFormMarkdown() {
  const sections = [];
  for (let i = 0; i < 20; i += 1) {
    sections.push(`## Section ${i + 1}: Distributed Reading Systems & Multilingual Fidelity`);
    sections.push(
      `Long-form reading pipelines must preserve **typographic nuance**, *semantic links*, and \`deterministic locators\` across [open specifications](https://example.org/spec/${i + 1}) without duplicating prose blobs in object storage.`
    );
    sections.push(
      `中文长文排版 🚀 需要确保 **UTF-16 偏移量**在 Cloudflare Workers、Django 与 Swift TextKit 2 之间完全一致，并保护 $100 与 $200 等货币文本不被误解析。`
    );
    sections.push(`> Architectural restraint in section ${i + 1} keeps scroll performance locked at 120Hz.`);
    sections.push(`- **Primary invariant ${i + 1}**: Single authoritative Markdown source per content version.`);
    sections.push(`- *Secondary invariant ${i + 1}*: Sidecar stores only locators, UTF-16 ranges, and media metadata.`);
    sections.push(`![Figure ${i + 1} pipeline diagram](https://cdn.example.org/fig-${i + 1}.png)`);
  }
  return sections.join("\n\n");
}

async function benchmarkFeedAndNewsletter(parseIterations) {
  const originalFetch = globalThis.fetch;
  let outboundFetchCalls = 0;
  globalThis.fetch = async () => {
    outboundFetchCalls += 1;
    throw new Error("Benchmarking #38 Feed/Newsletter MUST NOT make outbound network calls");
  };

  try {
    // 1. Feed suite: evals/feed-newsletter-conformance.json + sspai-feed.xml + JSON Feed 1.1
    const feedConformancePath = path.join(REPO_ROOT, "evals", "feed-newsletter-conformance.json");
    const feedSpec = JSON.parse(fs.readFileSync(feedConformancePath, "utf8"));
    const sspaiFeedRaw = fs.readFileSync(path.join(FIXTURES_DIR, "sspai-feed.xml"), "utf8");
    const jsonFeedRaw = JSON.stringify({
      version: "https://jsonfeed.org/version/1.1",
      title: "JSON Feed Engineering Notes",
      home_page_url: "https://jsonfeed.example.org/",
      items: [
        {
          id: "jf-bench-1",
          url: "https://jsonfeed.example.org/posts/markdown-first",
          title: "Markdown-First Feed Syndication",
          content_html:
            "<h2>Syndication Fidelity</h2><p>Canonical feeds retain <strong>inline emphasis</strong> and <a href=\"https://jsonfeed.example.org/spec\">specification links</a> without scraping twice.</p><table><thead><tr><th>Feed</th><th>Format</th></tr></thead><tbody><tr><td>JSON Feed</td><td>1.1</td></tr></tbody></table>",
        },
      ],
    });

    const feedInputs = [
      ...feedSpec.feeds.map((f) => ({
        id: f.id,
        format: f.format,
        url: f.feed_url,
        raw: f.raw,
        contentType: undefined,
      })),
      {
        id: "sspai-real-rss-feed",
        format: "rss",
        url: "https://sspai.com/feed",
        raw: sspaiFeedRaw,
        contentType: "application/rss+xml",
      },
      {
        id: "json-feed-1-1-rich-html",
        format: "json",
        url: "https://jsonfeed.example.org/feed.json",
        raw: jsonFeedRaw,
        contentType: "application/feed+json",
      },
    ];

    const feedResults = [];
    for (const feed of feedInputs) {
      const t0 = performance.now();
      const parsedFeed = parseCanonicalFeed(feed.raw, feed.url, { contentType: feed.contentType });
      const feedParseMs = Number((performance.now() - t0).toFixed(3));
      const firstEntry = parsedFeed?.entries?.[0];
      const entryHtml =
        firstEntry?.content_html ||
        firstEntry?.summary_html ||
        firstEntry?.content_text ||
        firstEntry?.summary_text ||
        "";
      const mdDoc = htmlToCanonicalMarkdown(entryHtml, firstEntry?.url || feed.url);
      const measured = measureMarkdownDocMetrics({
        markdownBody: mdDoc.markdown_body,
        sidecar: mdDoc.sidecar,
        blocks: mdDoc.blocks,
        baseUrl: firstEntry?.url || feed.url,
        parseIterations,
      });

      feedResults.push({
        id: feed.id,
        format: parsedFeed?.format || feed.format,
        entries_parsed: parsedFeed?.entries?.length || 0,
        feed_parse_ms: feedParseMs,
        md_parse_avg_ms: measured.avgParseMs,
        block_count: mdDoc.blocks.length,
        baseline_json_v1: measured.baseline_json_v1,
        target_markdown_v1: measured.target_markdown_v1,
        deltas_pct: measured.deltas_pct,
        retention: measured.retention,
      });
    }

    // 2. Newsletter suite: Gmail structured MIME vs Cloudflare Email Routing PostalMime parity
    const gmailPayload = {
      mimeType: "multipart/alternative",
      parts: [
        {
          mimeType: "text/plain",
          headers: [{ name: "Content-Type", value: "text/plain; charset=utf-8" }],
          body: { data: toBase64Url(NEWSLETTER_DIGEST_PLAIN) },
        },
        {
          mimeType: "text/html",
          headers: [{ name: "Content-Type", value: "text/html; charset=utf-8" }],
          body: { data: toBase64Url(NEWSLETTER_DIGEST_HTML) },
        },
      ],
    };
    const tGmail0 = performance.now();
    const gmailBodies = extractGmailStructuredBodies(gmailPayload);
    const gmailDoc = await normalizeNewsletterDocument({
      id: "bench_gmail_digest",
      threadId: "thr_bench",
      title: "Morning Markets & AI Digest",
      senderName: "Morning Digest",
      senderEmail: "editor@digest.example.com",
      listId: "<digest.example.com>",
      receivedAt: "2026-12-10T08:00:00.000Z",
      html: gmailBodies.html,
      plain: gmailBodies.plain,
      source: "gmail",
    });
    const gmailNormalizeMs = Number((performance.now() - tGmail0).toFixed(3));

    const boundary = "----=_Part_Bench_Digest_001";
    const rawMime = [
      "From: Morning Digest <editor@digest.example.com>",
      "To: user_tok@mail.getreaderpod.app",
      "Subject: Morning Markets & AI Digest",
      "Date: Thu, 10 Dec 2026 08:00:00 +0000",
      "List-Id: <digest.example.com>",
      "MIME-Version: 1.0",
      `Content-Type: multipart/alternative; boundary="${boundary}"`,
      "",
      `--${boundary}`,
      'Content-Type: text/plain; charset="utf-8"',
      "Content-Transfer-Encoding: base64",
      "",
      Buffer.from(NEWSLETTER_DIGEST_PLAIN, "utf8").toString("base64"),
      `--${boundary}`,
      'Content-Type: text/html; charset="utf-8"',
      "Content-Transfer-Encoding: base64",
      "",
      Buffer.from(NEWSLETTER_DIGEST_HTML, "utf8").toString("base64"),
      `--${boundary}--`,
    ].join("\r\n");

    const tFwd0 = performance.now();
    const parsedMime = await parseRawEmailWithPostalMime(new TextEncoder().encode(rawMime));
    const fwdDoc = await normalizeNewsletterDocument({
      id: "bench_fwd_digest",
      threadId: parsedMime.messageId,
      title: parsedMime.subject,
      senderName: parsedMime.fromName,
      senderEmail: parsedMime.fromAddress,
      listId: parsedMime.listId,
      receivedAt: "2026-12-10T08:00:00.000Z",
      html: parsedMime.html,
      plain: parsedMime.plain,
      source: "forwarding",
      malformedMime: parsedMime.malformedMime,
      mimeFallbackReason: parsedMime.fallbackReason,
    });
    const forwardingNormalizeMs = Number((performance.now() - tFwd0).toFixed(3));

    const nlParsed = parseMarkdownToCanonicalDocument(gmailDoc.markdown_body, null, {
      baseUrl: "https://digest.example.com/",
    });
    const nlMeasured = measureMarkdownDocMetrics({
      markdownBody: gmailDoc.markdown_body,
      sidecar: nlParsed.sidecar,
      blocks: gmailDoc.blocks,
      baseUrl: "https://digest.example.com/",
      parseIterations,
    });

    const newsletterResult = {
      id: "sanitized-multitable-newsletter-digest",
      gmail_normalize_ms: gmailNormalizeMs,
      forwarding_normalize_ms: forwardingNormalizeMs,
      md_parse_avg_ms: nlMeasured.avgParseMs,
      gmail_vs_forwarding_exact_parity:
        gmailDoc.markdown_body === fwdDoc.markdown_body &&
        gmailDoc.content_sha256 === fwdDoc.content_sha256 &&
        gmailDoc.word_count === fwdDoc.word_count &&
        gmailDoc.blocks.length === fwdDoc.blocks.length,
      visibility_zone: gmailDoc.visibility_zone,
      quality_status: gmailDoc.quality_status,
      word_count: gmailDoc.word_count,
      estimated_read_minutes: gmailDoc.estimated_read_minutes,
      preheader_stripped: !gmailDoc.markdown_body.includes("Hidden inbox preheader"),
      tracking_pixel_stripped: !gmailDoc.markdown_body.includes("track.example.com"),
      footer_stripped: !gmailDoc.markdown_body.toLowerCase().includes("unsubscribe"),
      has_data_tables: gmailDoc.has_data_tables,
      block_count: gmailDoc.blocks.length,
      baseline_json_v1: nlMeasured.baseline_json_v1,
      target_markdown_v1: nlMeasured.target_markdown_v1,
      deltas_pct: nlMeasured.deltas_pct,
      retention: nlMeasured.retention,
    };

    return {
      outbound_fetch_calls: outboundFetchCalls,
      feeds: feedResults,
      newsletter: newsletterResult,
    };
  } finally {
    globalThis.fetch = originalFetch;
  }
}

async function main() {
  const htmlFixtures = fs
    .readdirSync(FIXTURES_DIR)
    .filter((f) => f.endsWith(".html"))
    .sort();

  const perFixture = [];
  const PARSE_ITERATIONS = 25;

  for (const filename of htmlFixtures) {
    const html = fs.readFileSync(path.join(FIXTURES_DIR, filename), "utf8");
    const url = FIXTURE_URLS[filename] || `https://example.org/fixtures/${filename}`;

    const extractStart = performance.now();
    const extracted = await extractArticleFromHtml(html, url);
    const extractMs = Number((performance.now() - extractStart).toFixed(3));

    const blocks = extracted.blocks || [];
    const markdownBody = extracted.markdown_body || "";
    const sidecar = extracted.sidecar || { blocks: [] };

    const measured = measureMarkdownDocMetrics({
      markdownBody,
      sidecar,
      blocks,
      baseUrl: url,
      parseIterations: PARSE_ITERATIONS,
    });

    const hasDistinctHeroCover =
      Boolean(extracted.hero_image_url) &&
      !measured.warmed.blocks.some(
        (b) =>
          (b.block_type === "image" || b.block_type === "cover") &&
          b.media_ref === extracted.hero_image_url
      );
    const rawEditorialImages = extracted.quality_signals?.raw_img_count ?? 0;
    const editorialImagesRetained =
      measured.retention.body_images_retained + (hasDistinctHeroCover ? 1 : 0);

    perFixture.push({
      fixture: filename,
      provider: extracted.extractor_provider,
      block_count: blocks.length,
      extract_ms: extractMs,
      md_parse_avg_ms: measured.avgParseMs,
      baseline_json_v1: measured.baseline_json_v1,
      target_markdown_v1: measured.target_markdown_v1,
      deltas_pct: measured.deltas_pct,
      retention: {
        raw_editorial_images: rawEditorialImages,
        body_images_retained: measured.retention.body_images_retained,
        has_cover_image: Boolean(extracted.quality_signals?.has_cover_image || extracted.hero_image_url),
        editorial_images_retained: editorialImagesRetained,
        headings_retained: measured.retention.headings_retained,
        baseline_links_retained: measured.retention.baseline_links_retained,
        target_links_retained: measured.retention.target_links_retained,
        target_inline_styles_retained: measured.retention.target_inline_styles_retained,
        code_blocks_retained: measured.retention.code_blocks_retained,
        tables_retained: measured.retention.tables_retained,
        locator_parity_ok: measured.retention.locator_parity_ok,
        sidecar_no_duplicate_prose: measured.retention.sidecar_no_duplicate_prose,
      },
    });
  }

  // Realistic 140-block multilingual long-form essay benchmark
  const longFormMd = build140BlockLongFormMarkdown();
  const longFormParsed = parseMarkdownToCanonicalDocument(longFormMd);
  const longFormMeasured = measureMarkdownDocMetrics({
    markdownBody: longFormMd,
    sidecar: longFormParsed.sidecar,
    blocks: longFormParsed.blocks,
    baseUrl: "https://example.org/essays/longform",
    parseIterations: PARSE_ITERATIONS,
  });

  // Content G (#38) RSS/Atom/JSON Feed & Sanitized Newsletter benchmarks
  const contentG = await benchmarkFeedAndNewsletter(PARSE_ITERATIONS);

  const sum = (fn) => perFixture.reduce((acc, row) => acc + fn(row), 0);
  const totalBaselineRaw = sum((r) => r.baseline_json_v1.raw_bytes);
  const totalBaselineGzip = sum((r) => r.baseline_json_v1.gzip_bytes);
  const totalMdRaw = sum((r) => r.target_markdown_v1.markdown_raw_bytes);
  const totalMdGzip = sum((r) => r.target_markdown_v1.markdown_gzip_bytes);
  const totalSidecarRaw = sum((r) => r.target_markdown_v1.sidecar_raw_bytes);
  const totalSidecarGzip = sum((r) => r.target_markdown_v1.sidecar_gzip_bytes);
  const totalCombinedRaw = sum((r) => r.target_markdown_v1.combined_raw_bytes);
  const totalCombinedGzip = sum((r) => r.target_markdown_v1.combined_gzip_bytes);
  const totalEnvelopeGzip = sum((r) => r.target_markdown_v1.single_envelope_gzip_bytes);
  const totalBaselineTokens = sum((r) => r.baseline_json_v1.ai_context_tokens);
  const totalTargetTokens = sum((r) => r.target_markdown_v1.ai_context_tokens);
  const totalParseMs = Number(sum((r) => r.md_parse_avg_ms).toFixed(3));
  const avgParseMsAcrossFixtures = Number((totalParseMs / Math.max(1, perFixture.length)).toFixed(3));

  const report = {
    benchmark: "readerpod-markdown-v1-vs-json-v1",
    fixture_count: perFixture.length,
    parse_iterations_per_fixture: PARSE_ITERATIONS,
    aggregate: {
      baseline_json_v1: {
        raw_bytes: totalBaselineRaw,
        gzip_bytes: totalBaselineGzip,
        ai_context_tokens: totalBaselineTokens,
      },
      target_markdown_v1: {
        markdown_raw_bytes: totalMdRaw,
        markdown_gzip_bytes: totalMdGzip,
        sidecar_raw_bytes: totalSidecarRaw,
        sidecar_gzip_bytes: totalSidecarGzip,
        combined_raw_bytes: totalCombinedRaw,
        combined_gzip_bytes: totalCombinedGzip,
        single_envelope_gzip_bytes: totalEnvelopeGzip,
        ai_context_tokens: totalTargetTokens,
        avg_parse_ms_per_fixture: avgParseMsAcrossFixtures,
        total_parse_ms_all_fixtures: totalParseMs,
      },
      deltas_pct: {
        markdown_only_raw_vs_v1_json: pctDelta(totalBaselineRaw, totalMdRaw),
        markdown_only_gzip_vs_v1_json: pctDelta(totalBaselineGzip, totalMdGzip),
        combined_raw_vs_v1_json: pctDelta(totalBaselineRaw, totalCombinedRaw),
        combined_gzip_vs_v1_json: pctDelta(totalBaselineGzip, totalCombinedGzip),
        single_envelope_gzip_vs_v1_json: pctDelta(totalBaselineGzip, totalEnvelopeGzip),
        ai_context_tokens: pctDelta(totalBaselineTokens, totalTargetTokens),
      },
      retention_totals: {
        raw_editorial_images: sum((r) => r.retention.raw_editorial_images),
        body_images_retained: sum((r) => r.retention.body_images_retained),
        editorial_images_retained: sum((r) => r.retention.editorial_images_retained),
        headings_retained: sum((r) => r.retention.headings_retained),
        baseline_links_retained: sum((r) => r.retention.baseline_links_retained),
        target_links_retained: sum((r) => r.retention.target_links_retained),
        target_inline_styles_retained: sum((r) => r.retention.target_inline_styles_retained),
        code_blocks_retained: sum((r) => r.retention.code_blocks_retained),
        tables_retained: sum((r) => r.retention.tables_retained),
        all_locators_100pct_parity: perFixture.every((r) => r.retention.locator_parity_ok),
        all_sidecars_no_duplicate_prose: perFixture.every((r) => r.retention.sidecar_no_duplicate_prose),
      },
    },
    longform_140_blocks: {
      block_count: longFormParsed.blocks.length,
      md_parse_avg_ms: longFormMeasured.avgParseMs,
      baseline_json_v1: longFormMeasured.baseline_json_v1,
      target_markdown_v1: longFormMeasured.target_markdown_v1,
      deltas_pct: longFormMeasured.deltas_pct,
      retention: longFormMeasured.retention,
    },
    content_g_38: contentG,
    fixtures: perFixture,
  };

  console.log(JSON.stringify(report, null, 2));
}

main().catch((err) => {
  console.error("Benchmark failed:", err);
  process.exit(1);
});
