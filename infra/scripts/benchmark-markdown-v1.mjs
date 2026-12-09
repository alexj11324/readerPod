#!/usr/bin/env node
/**
 * ReaderPod #33 Reproducible Benchmark:
 * Baseline A (Canonical JSON v1 payload) vs. Target B (markdown_v1 + minimal sidecar)
 * across all 16 HTML fixtures in infra/workers/__tests__/fixtures/.
 *
 * Usage:
 *   cd infra && node --import ./workers/__tests__/ts-loader.mjs ./scripts/benchmark-markdown-v1.mjs
 */

import fs from "node:fs";
import path from "node:path";
import zlib from "node:zlib";
import { fileURLToPath } from "node:url";

import { extractArticleFromHtml } from "../workers/extract.ts";
import { parseMarkdownToCanonicalDocument } from "../workers/markdown-content.ts";
import { buildFolioMarkdownContext } from "../workers/index.ts";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const FIXTURES_DIR = path.resolve(__dirname, "../workers/__tests__/fixtures");

const FIXTURE_URLS = {
  "aeon-essay.html": "https://aeon.co/essays/how-maps-invented-modern-memory",
  "aeon-video.html": "https://aeon.co/videos/dexterity-yields-beauty-in-the-ancient-indigenous-art-of-grass-weaving",
  "ft-paywall.html": "https://www.ft.com/content/12345678-sample-article",
  "gbk-chinese-article.html": "https://legacy-tech.cn/articles/gbk-typography.html",
  "guardian-illustrated.html": "https://www.theguardian.com/lifeandstyle/2020/sep/04/oliver-burkemans-last-column",
  "malformed-html.html": "https://indie-blog.example.org/broken-markup",
  "medium-article.html": "https://medium.com/@elena/designing-calm-typography-for-bilingual-readers",
  "nyt-longform.html": "https://www.nytimes.com/2026/04/05/us/politics/elizabeth-warren-trump.html",
  "paywalled-preview.html": "https://www.bloomberg.com/news/articles/2026-05-01/sovereign-ai-cloud-race",
  "personal-blog-essay.html": "https://www.oliverburkeman.com/river",
  "shift-jis-japanese-article.html": "https://jp-typography.example.jp/articles/digital-reading.html",
  "substack-newsletter.html": "https://stratechery.substack.com/p/second-wave-edge-compute",
  "wechat-official-account.html": "https://mp.weixin.qq.com/s/test-article-2026",
  "wsj-paywall.html": "https://www.wsj.com/markets/bonds/sample-rate-decision",
  "x-thread.html": "https://x.com/karpathy/status/192837465001",
  "youtube-transcript.html": "https://www.youtube.com/watch?v=swift6demo26",
};

function byteLen(str) {
  return Buffer.byteLength(str, "utf8");
}

function gzipLen(str) {
  return zlib.gzipSync(Buffer.from(str, "utf8"), { level: 6 }).byteLength;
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

    // Baseline A: Canonical JSON v1 payload (no rich_spans / no markdown_body)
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

    // Target B: Canonical markdown_v1 body + minimal sidecar (zero duplicated plain_text)
    const sidecarJson = JSON.stringify(sidecar);
    const targetCombinedRawBytes = byteLen(markdownBody) + byteLen(sidecarJson);
    const targetCombinedGzipBytes = gzipLen(markdownBody) + gzipLen(sidecarJson);
    const targetEnvelopeJson = JSON.stringify({ markdown_body: markdownBody, sidecar });
    const targetEnvelopeGzipBytes = gzipLen(targetEnvelopeJson);

    // Measure parseMarkdownToCanonicalDocument CPU parse ms (warmed up)
    const warmed = parseMarkdownToCanonicalDocument(markdownBody, sidecar, { baseUrl: url });
    const parseStart = performance.now();
    for (let iter = 0; iter < PARSE_ITERATIONS; iter += 1) {
      parseMarkdownToCanonicalDocument(markdownBody, sidecar, { baseUrl: url });
    }
    const avgParseMs = Number(((performance.now() - parseStart) / PARSE_ITERATIONS).toFixed(3));

    // Measure Folio AI context tokens: Baseline JSON blocks vs Target compact locator-tagged Markdown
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

    // Structural retention & parity matrix
    const baselineLinks = 0; // v1 JSON stripped all inline links
    const targetLinks = warmed.blocks.reduce(
      (sum, b) => sum + b.rich_spans.filter((s) => s.kind === "link").length,
      0
    );
    const targetInlineStyles = warmed.blocks.reduce(
      (sum, b) => sum + b.rich_spans.filter((s) => s.kind !== "link").length,
      0
    );
    const imagesRetained = warmed.blocks.filter(
      (b) => b.block_type === "image" || b.block_type === "cover" || (b.block_type === "video" && Boolean(b.media_ref))
    ).length;
    const headingsRetained = warmed.blocks.filter((b) => b.block_type === "heading").length;
    const codeRetained = warmed.blocks.filter((b) => b.block_type === "code").length;
    const tablesRetained = warmed.blocks.filter((b) => b.block_type === "table").length;
    const locatorParityOk =
      warmed.blocks.length === blocks.length &&
      warmed.blocks.every((b, idx) => b.locator_id === blocks[idx].locator_id);
    const sidecarHasNoPlainText = sidecar.blocks.every(
      (sb) => !Object.prototype.hasOwnProperty.call(sb, "plain_text")
    );

    perFixture.push({
      fixture: filename,
      provider: extracted.extractor_provider,
      block_count: blocks.length,
      extract_ms: extractMs,
      md_parse_avg_ms: avgParseMs,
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
        single_envelope_gzip_vs_v1_json: pctDelta(gzipLen(baselineV1Payload), targetEnvelopeGzipBytes),
        ai_context_tokens: pctDelta(baselineTokens, targetTokens),
      },
      retention: {
        raw_editorial_images: extracted.quality_signals?.raw_img_count ?? 0,
        images_retained: imagesRetained,
        headings_retained: headingsRetained,
        baseline_links_retained: baselineLinks,
        target_links_retained: targetLinks,
        target_inline_styles_retained: targetInlineStyles,
        code_blocks_retained: codeRetained,
        tables_retained: tablesRetained,
        locator_parity_ok: locatorParityOk,
        sidecar_no_duplicate_prose: sidecarHasNoPlainText,
      },
    });
  }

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
        images_retained: sum((r) => r.retention.images_retained),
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
    fixtures: perFixture,
  };

  console.log(JSON.stringify(report, null, 2));
}

main().catch((err) => {
  console.error("Benchmark failed:", err);
  process.exit(1);
});
