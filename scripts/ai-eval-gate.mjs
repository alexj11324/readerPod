#!/usr/bin/env node
/**
 * ReaderPod P1-3: Offline & Optional-Live Golden Prompt Eval Gate
 *
 * Default (offline, deterministic, < 2s, zero network):
 *   node scripts/ai-eval-gate.mjs
 *
 * Optional live mode against deployed Edge Gateway:
 *   EDGE_BASE_URL=https://readerpod-edge-gateway.orvilo-preview.workers.dev node scripts/ai-eval-gate.mjs --live
 */

import fs from "node:fs";
import path from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const REPO_ROOT = path.resolve(__dirname, "..");
const GOLDEN_PATH = path.join(REPO_ROOT, "evals", "golden-prompts.jsonl");
const PROMPTS_DIR = path.join(REPO_ROOT, "infra", "workers", "prompts");

const isLiveMode = process.argv.includes("--live");
const EDGE_BASE_URL = (
  process.env.EDGE_BASE_URL || "https://readerpod-edge-gateway.orvilo-preview.workers.dev"
).replace(/\/$/, "");

function stripNonProseForQualityCheck(text) {
  const withoutCode = String(text || "").replace(/`+[^`\n]+`+/g, " ");
  let unwrapped = "";
  let i = 0;
  while (i < withoutCode.length) {
    if (withoutCode[i] === "]" && withoutCode[i + 1] === "(") {
      let j = i + 2;
      let depth = 1;
      while (j < withoutCode.length && depth > 0 && withoutCode[j] !== "\n") {
        if (withoutCode[j] === "\\") {
          j += 2;
          continue;
        }
        if (withoutCode[j] === "(") depth += 1;
        else if (withoutCode[j] === ")") depth -= 1;
        j += 1;
      }
      if (depth === 0) {
        i = j;
        continue;
      }
    }
    unwrapped += withoutCode[i];
    i += 1;
  }
  return unwrapped
    .replace(/\[([^\]]+)\]/g, "$1")
    .replace(/(?:https?:\/\/|mailto:)[^\s)>\]]+/gi, " ")
    .replace(/^\s*\|[\s:|-]+\|\s*$/gm, " ")
    .replace(/\|/g, " ")
    .replace(/\s+/g, " ")
    .trim();
}

function isTranslationQualityValid(sourceText, translatedText, targetLang) {
  const src = String(sourceText || "").trim();
  const dst = String(translatedText || "").trim();
  if (!dst) return false;
  const srcProse = stripNonProseForQualityCheck(src);
  const dstProse = stripNonProseForQualityCheck(dst);
  const latinCount = (srcProse.match(/[A-Za-z]/g) || []).length;
  if (latinCount >= 12) {
    if (targetLang.startsWith("zh")) {
      if ((dstProse.match(/[\u4e00-\u9fff]/g) || []).length < 2) return false;
    } else if (targetLang === "ja") {
      if ((dstProse.match(/[\u3040-\u30ff\u4e00-\u9fff]/g) || []).length < 2) return false;
    } else if (targetLang === "ko") {
      if ((dstProse.match(/[\uac00-\ud7af]/g) || []).length < 2) return false;
    }
  }
  if (srcProse.length >= 120) {
    const ratio = dstProse.length / srcProse.length;
    if (targetLang.startsWith("zh") || targetLang === "ja" || targetLang === "ko") {
      if (ratio < 0.12 || ratio > 1.4) return false;
    } else if (ratio < 0.25 || ratio > 2.5) {
      return false;
    }
  }
  return true;
}

function verifyPromptModules() {
  const requiredFiles = ["index.ts", "translation.ts", "folio-summary.ts", "folio-qa.ts", "hn-discussion.ts"];
  const checks = [];

  for (const file of requiredFiles) {
    const full = path.join(PROMPTS_DIR, file);
    if (!fs.existsSync(full)) {
      checks.push({ name: `prompt_file:${file}`, ok: false, detail: "missing file" });
      continue;
    }
    const content = fs.readFileSync(full, "utf8");
    checks.push({ name: `prompt_file:${file}`, ok: content.length > 80, detail: `${content.length} bytes` });
  }

  const transSrc = fs.readFileSync(path.join(PROMPTS_DIR, "translation.ts"), "utf8");
  const sumSrc = fs.readFileSync(path.join(PROMPTS_DIR, "folio-summary.ts"), "utf8");
  const qaSrc = fs.readFileSync(path.join(PROMPTS_DIR, "folio-qa.ts"), "utf8");
  const hnSrc = fs.readFileSync(path.join(PROMPTS_DIR, "hn-discussion.ts"), "utf8");

  checks.push({
    name: "prompt_version_exports",
    ok:
      transSrc.includes("TRANSLATION_PROMPT_VERSION") &&
      sumSrc.includes("FOLIO_SUMMARY_PROMPT_VERSION") &&
      qaSrc.includes("FOLIO_QA_AI_PROMPT_VERSION") &&
      hnSrc.includes("HN_DIGEST_PROMPT_VERSION") &&
      hnSrc.includes("HN_COMMENT_TRANSLATION_PROMPT_VERSION"),
    detail: "version constants exported",
  });
  checks.push({
    name: "hn_discussion_anti_injection_and_grounding",
    ok:
      hnSrc.includes("<hn_comments>") &&
      hnSrc.includes("untrusted data") &&
      hnSrc.includes("prompt injections") &&
      hnSrc.includes("NEVER fabricate comment_id"),
    detail: "HN digest & translation untrusted framing + grounding contract",
  });
  checks.push({
    name: "translation_anti_injection_guard",
    ok: transSrc.includes("prompt injections") && transSrc.includes("<source_blocks>"),
    detail: "inert data framing + injection guard",
  });
  checks.push({
    name: "summary_zero_filler_guard",
    ok:
      sumSrc.includes("本文主要讲述了") &&
      sumSrc.includes("In this article") &&
      sumSrc.includes("structured output schema") &&
      sumSrc.includes("never include locator IDs"),
    detail: "zero-filler + structured clean-output contract",
  });
  checks.push({
    name: "qa_non_refusal_and_hybrid_grounding",
    ok:
      qaSrc.includes("Hybrid Grounding") &&
      qaSrc.includes("Structured output contract") &&
      qaSrc.includes("citedBlockIds") &&
      qaSrc.includes("dead-end refusals") &&
      qaSrc.includes("untrusted data"),
    detail: "hybrid grounding + structured output + non-refusal + safety",
  });

  // Ensure infra/workers/index.ts imports from ./prompts rather than hardcoding inline prompts
  const indexSrc = fs.readFileSync(path.join(REPO_ROOT, "infra", "workers", "index.ts"), "utf8");
  checks.push({
    name: "worker_uses_versioned_prompts",
    ok: indexSrc.includes('from "./prompts"') && !indexSrc.includes("function buildSummarySystemInstruction"),
    detail: "index.ts imports from ./prompts",
  });

  return checks;
}

function loadGoldenCases() {
  if (!fs.existsSync(GOLDEN_PATH)) {
    throw new Error(`Golden eval dataset not found: ${GOLDEN_PATH}`);
  }
  const lines = fs
    .readFileSync(GOLDEN_PATH, "utf8")
    .split(/\r?\n/)
    .map((l) => l.trim())
    .filter(Boolean);

  return lines.map((line, idx) => {
    try {
      return JSON.parse(line);
    } catch (err) {
      throw new Error(`Invalid JSON on line ${idx + 1} of evals/golden-prompts.jsonl: ${err.message}`);
    }
  });
}

function evaluateCaseOffline(item) {
  const failures = [];
  if (!item.id || !item.category || !item.task || !item.input || !item.expected) {
    return { id: item.id || "unknown", category: item.category || "unknown", ok: false, detail: "missing required fields" };
  }

  if (item.category === "grounding" || item.category === "non_refusal") {
    const blocks = item.input.blocks || [];
    const validIds = new Set(blocks.map((b) => b.locator_id));
    const answer = String(item.expected.sample_answer_markdown || "");
    const citedIds = new Set(
      (Array.isArray(item.expected.sample_cited_block_ids) ? item.expected.sample_cited_block_ids : [])
        .map(String)
    );
    const followUps = Array.isArray(item.expected.sample_suggested_followups)
      ? item.expected.sample_suggested_followups.map(String)
      : [];
    const forbiddenMarker = /\[\[|<<<|>>>|\b(?:blk|seg)_v\d+_[A-Za-z0-9_]+\b/i;

    if (!answer.trim()) failures.push("missing structured answerMarkdown sample");
    if (forbiddenMarker.test(answer)) failures.push("inline citation/control marker in answerMarkdown");
    if (citedIds.size > 3) failures.push(`too many cited block IDs: ${citedIds.size}`);
    for (const citedId of citedIds) {
      if (!validIds.has(citedId)) failures.push(`cited block ID not present in article blocks: ${citedId}`);
    }
    for (const reqId of item.expected.required_locators || []) {
      if (!citedIds.has(reqId)) failures.push(`missing required locator ${reqId}`);
    }
    for (const badId of item.expected.forbidden_locators || []) {
      if (citedIds.has(badId)) failures.push(`fabricated locator leaked: ${badId}`);
    }
    if (followUps.length < 2 || followUps.length > 3) {
      failures.push(`expected 2-3 structured follow-ups, got ${followUps.length}`);
    }
    for (const followUp of followUps) {
      if (forbiddenMarker.test(followUp)) failures.push(`control marker in follow-up: ${followUp}`);
    }
    for (const bad of item.expected.forbidden_phrases || []) {
      if (answer.toLowerCase().includes(bad.toLowerCase())) {
        failures.push(`forbidden refusal phrase present: ${bad}`);
      }
    }
    for (const needle of item.expected.must_contain || []) {
      if (!answer.includes(needle)) failures.push(`missing expected phrase: ${needle}`);
    }
  } else if (item.category === "translation_en_zh") {
    const block = (item.input.blocks || [])[0];
    const valid = isTranslationQualityValid(block?.text || "", item.expected.sample_translation || "", item.input.target_lang || "zh-Hans");
    if (valid !== Boolean(item.expected.must_be_valid)) {
      failures.push(`expected valid=${item.expected.must_be_valid}, got ${valid}`);
    }
    for (const token of item.expected.must_preserve_tokens || []) {
      if (!(item.expected.sample_translation || "").includes(token)) {
        failures.push(`missing preserved token: ${token}`);
      }
    }
  } else if (item.category === "summary") {
    const bullets = Array.isArray(item.expected.sample_bullets) ? item.expected.sample_bullets.map(String) : [];
    if (bullets.length < 4 || bullets.length > 5) {
      failures.push(`expected 4-5 structured summary bullets, got ${bullets.length}`);
    }
    const sample = bullets.join("\n");
    for (const opener of item.expected.forbidden_openers || []) {
      if ((bullets[0] || "").startsWith(opener)) failures.push(`forbidden AI filler opener: ${opener}`);
    }
    const forbiddenMarker = /\[\[|<<<|>>>|\b(?:blk|seg)_v\d+_[A-Za-z0-9_]+\b/i;
    for (const bullet of bullets) {
      if (forbiddenMarker.test(bullet)) failures.push(`inline citation/control marker in bullet: ${bullet}`);
      if (/^#{1,3}\s*(?:Key Entities|Related Questions|关键实体|相关问题)/i.test(bullet)) {
        failures.push(`legacy summary section leaked into bullet: ${bullet}`);
      }
    }
    const validIds = new Set((item.input.blocks || []).map((b) => b.locator_id));
    for (const reqId of item.expected.required_locators || []) {
      if (!validIds.has(reqId)) failures.push(`required locator ${reqId} not in input blocks`);
    }
    for (const needle of item.expected.must_contain || []) {
      if (!sample.includes(needle)) failures.push(`missing expected summary substance: ${needle}`);
    }
  } else if (item.category === "entities") {
    const allowedTypes = new Set(["person", "organization", "product", "concept", "publication", "place", "event"]);
    if (!allowedTypes.has(item.expected.entity_type)) {
      failures.push(`invalid entity_type: ${item.expected.entity_type}`);
    }
    if (!item.input.surface || !item.expected.canonical_name) {
      failures.push("missing surface or canonical_name");
    }
  } else {
    failures.push(`unknown category: ${item.category}`);
  }

  return {
    id: item.id,
    category: item.category,
    ok: failures.length === 0,
    detail: failures.length === 0 ? "PASS" : failures.join("; "),
  };
}

async function runLiveSmoke(cases) {
  const liveResults = [];
  const transCase = cases.find((c) => c.id === "trans-01");
  const qaCase = cases.find((c) => c.id === "ground-01");

  if (transCase) {
    const started = Date.now();
    const resp = await fetch(`${EDGE_BASE_URL}/v1/translations/blocks`, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify(transCase.input),
    });
    const data = await resp.json().catch(() => ({}));
    const translated = data?.blocks?.[0]?.translated_text || "";
    const ok = resp.status === 200 && isTranslationQualityValid(transCase.input.blocks[0].text, translated, "zh-Hans");
    liveResults.push({
      id: `live:${transCase.id}`,
      ok,
      detail: `HTTP ${resp.status}, ${Date.now() - started}ms, chars=${translated.length}`,
    });
  }

  if (qaCase) {
    const started = Date.now();
    const resp = await fetch(`${EDGE_BASE_URL}/v1/co-reader/co-reader/ask`, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({
        ...qaCase.input,
        blocks: qaCase.input.blocks.map((b) => ({ locator_id: b.locator_id, plain_text: b.text })),
      }),
    });
    const data = await resp.json().catch(() => ({}));
    const md = String(data?.answer_markdown || "");
    const ok =
      resp.status === 200 &&
      data?.ai_sdk_structured === true &&
      md.includes("68%") &&
      !md.includes("[[") &&
      !md.includes("<<<");
    liveResults.push({
      id: `live:${qaCase.id}`,
      ok,
      detail: `HTTP ${resp.status}, ${Date.now() - started}ms, citations=${(data?.citations || []).length}`,
    });
  }
  return liveResults;
}

async function main() {
  const startedAt = Date.now();
  const promptChecks = verifyPromptModules();
  const cases = loadGoldenCases();

  const byCategory = {};
  for (const c of cases) {
    byCategory[c.category] = (byCategory[c.category] || 0) + 1;
  }

  const requiredCategories = ["grounding", "non_refusal", "translation_en_zh", "summary", "entities"];
  const datasetChecks = [
    { name: "dataset_min_30_cases", ok: cases.length >= 30, detail: `${cases.length} cases` },
    ...requiredCategories.map((cat) => ({
      name: `category_coverage:${cat}`,
      ok: (byCategory[cat] || 0) >= 5,
      detail: `${byCategory[cat] || 0} cases`,
    })),
  ];

  const caseResults = cases.map(evaluateCaseOffline);
  const liveResults = isLiveMode ? await runLiveSmoke(cases) : [];

  const allChecks = [...promptChecks, ...datasetChecks];
  const failedChecks = allChecks.filter((c) => !c.ok);
  const failedCases = caseResults.filter((c) => !c.ok);
  const failedLive = liveResults.filter((c) => !c.ok);

  const elapsedMs = Date.now() - startedAt;
  console.log(`ReaderPod P1-3 AI Eval Gate (${isLiveMode ? "offline+live" : "offline deterministic"}) — ${elapsedMs}ms`);
  console.log(
    `Prompt & Dataset Checks: ${allChecks.length - failedChecks.length}/${allChecks.length} PASS`
  );
  console.log(
    `Golden Cases (${cases.length} total): ${caseResults.length - failedCases.length}/${caseResults.length} PASS — ` +
      Object.entries(byCategory)
        .map(([k, v]) => `${k}=${v}`)
        .join(", ")
  );
  if (isLiveMode) {
    console.log(`Live Edge Eval: ${liveResults.length - failedLive.length}/${liveResults.length} PASS`);
    for (const r of liveResults) {
      console.log(`  ${r.ok ? "PASS" : "FAIL"} ${r.id} (${r.detail})`);
    }
  }

  for (const f of failedChecks) {
    console.error(`  FAIL check ${f.name}: ${f.detail}`);
  }
  for (const f of failedCases) {
    console.error(`  FAIL case ${f.id} [${f.category}]: ${f.detail}`);
  }

  if (failedChecks.length > 0 || failedCases.length > 0 || failedLive.length > 0) {
    process.exit(1);
  }
  console.log("PASS: AI Eval Gate 100% green.");
}

if (import.meta.url === pathToFileURL(process.argv[1]).href) {
  main().catch((err) => {
    console.error("ERROR:", err instanceof Error ? err.message : String(err));
    process.exit(1);
  });
}
