import assert from "node:assert/strict";
import { describe, it } from "node:test";

import {
  JEV_ARTICLE_INTEL_VERSION,
  JEV_CONTENT_FORMAT_CRITERIA,
  NON_STANDALONE_JEV_FORMATS,
  buildDiscoverArticleIntelQuestions,
  callJevSystemOne,
  classifyDiscoverArticleBatchWithJev,
  classifyDiscoverArticleWithJev,
  evaluateDiscoverArticleJevAnswers,
  readJevBudgetLedger,
  recordJevUsageBatch,
  rerankCandidatesWithJev,
} from "../jev.ts";

function makeMemoryR2Bucket() {
  const store = new Map();
  return {
    store,
    async get(key) {
      if (!store.has(key)) return null;
      const raw = store.get(key);
      return {
        async text() {
          return raw;
        },
        async json() {
          return JSON.parse(raw);
        },
      };
    },
    async put(key, value) {
      store.set(key, typeof value === "string" ? value : String(value));
    },
  };
}

function makeCasMemoryR2Bucket({
  failFirstWrite = false,
  throwFirstWrite = false,
  commitThenThrowFirstWrite = false,
} = {}) {
  const store = new Map();
  let version = 0;
  let writes = 0;
  return {
    store,
    async get(key) {
      if (!store.has(key)) return null;
      const entry = store.get(key);
      return {
        etag: entry.etag,
        async text() {
          return entry.body;
        },
        async json() {
          return JSON.parse(entry.body);
        },
      };
    },
    async put(key, value, options = {}) {
      writes += 1;
      const existing = store.get(key);
      const onlyIf = options.onlyIf;
      if (onlyIf?.etagMatches && existing?.etag !== onlyIf.etagMatches) return null;
      if (onlyIf instanceof Headers && onlyIf.get("if-none-match") === "*" && existing) return null;
      if (throwFirstWrite && writes === 1) throw new Error("simulated_r2_throttle");
      if (failFirstWrite && writes === 1) return null;
      version += 1;
      store.set(key, {
        body: typeof value === "string" ? value : String(value),
        etag: `etag-${version}`,
      });
      if (commitThenThrowFirstWrite && writes === 1) throw new Error("simulated_lost_acknowledgement");
      return { key };
    },
  };
}

function makeEssayAnswers(overrides = {}) {
  return {
    content_format: {
      type: "choice",
      choice: overrides.contentFormat || "standalone_essay_or_report",
      confidence: overrides.formatProb ?? 0.94,
      probabilities: {
        [overrides.contentFormat || "standalone_essay_or_report"]: overrides.formatProb ?? 0.94,
        other: 0.06,
      },
    },
    is_standalone_reading: { type: "noul", noul: overrides.standalone ?? 0.95 },
    is_promotional_dominant: { type: "noul", noul: overrides.promo ?? 0.04 },
    is_seo_filler_or_repetitive: { type: "noul", noul: overrides.seo ?? 0.03 },
    has_substantive_information: { type: "noul", noul: overrides.substantive ?? 0.92 },
    fits_canonical_topic: { type: "noul", noul: overrides.fitsTopic ?? 0.94 },
    primary_topic: {
      type: "choice",
      choice: overrides.topic || "science",
      confidence: 0.82,
      probabilities: {
        [overrides.topic || "science"]: 0.82,
        philosophy: 0.25,
      },
    },
    timeliness_type: {
      type: "choice",
      choice: overrides.timelinessType || "timely_discussion",
      confidence: 0.84,
      probabilities: {
        [overrides.timelinessType || "timely_discussion"]: 0.84,
        evergreen_deep: overrides.timelinessType === "evergreen_deep" ? 0.84 : 0.1,
      },
    },
    substantive_depth_score: {
      type: "score",
      score: overrides.depth ?? 2.6,
      confidence: 0.86,
      legend: { "0": "non-standalone", "1": "brief", "2": "solid", "3": "deep" },
      probabilities: overrides.depthProbs || { "0": 0.02, "1": 0.08, "2": 0.32, "3": 0.58 },
    },
  };
}

describe("TypeSafe Jev System One Edge Client (article_intel_v3 & batched rerank_v2)", () => {
  it("defines atomic content_format and is_standalone_reading questions with concrete criteria", () => {
    assert.equal(JEV_ARTICLE_INTEL_VERSION, "article_intel_v3");
    const questions = buildDiscoverArticleIntelQuestions("`articles.a0`");
    assert.ok(questions.content_format && questions.content_format.type === "choice");
    assert.ok(questions.is_standalone_reading && questions.is_standalone_reading.type === "noul");
    assert.ok(questions.content_format.instructions.includes("`articles.a0`"));
    assert.ok(questions.is_standalone_reading.criteria?.true);
    assert.ok(questions.is_standalone_reading.criteria?.false);
    assert.ok(questions.timeliness_type && questions.timeliness_type.type === "choice");
    assert.ok("evergreen_deep" in (questions.timeliness_type.criteria || {}));
    assert.ok("community_open_thread_or_ama" in JEV_CONTENT_FORMAT_CRITERIA);
    assert.ok(NON_STANDALONE_JEV_FORMATS.has("community_open_thread_or_ama"));
    assert.ok(NON_STANDALONE_JEV_FORMATS.has("classifieds_or_job_board"));
    assert.ok(NON_STANDALONE_JEV_FORMATS.has("housekeeping_or_announcement"));
    assert.ok(NON_STANDALONE_JEV_FORMATS.has("link_roundup_or_stub"));
    assert.equal(NON_STANDALONE_JEV_FORMATS.has("standalone_essay_or_report"), false);
  });

  it("truth table suppresses Open Thread 463 even when literal has_substantive_information is high and promo/SEO are low", () => {
    // Reproduces ACX Open Thread 463 failure mode: not an ad, not SEO clickbait, and literal
    // reading of the Our World In Data hiring bulletin yields high has_substantive_information!
    const openThreadEval = evaluateDiscoverArticleJevAnswers(
      makeEssayAnswers({
        contentFormat: "community_open_thread_or_ama",
        formatProb: 0.96,
        standalone: 0.06,
        promo: 0.04,
        seo: 0.05,
        substantive: 0.72,
        depth: 0.5,
      }),
      { hasSummary: true }
    );
    assert.equal(openThreadEval.triageAction, "suppress_from_discover");
    assert.equal(openThreadEval.contentFormat, "community_open_thread_or_ama");
    assert.ok(openThreadEval.compositeScore <= 0.25);

    // Even on metadata_only (e.g. missing excerpt), an unambiguous Open Thread format suppresses
    const openThreadMetaOnly = evaluateDiscoverArticleJevAnswers(
      makeEssayAnswers({
        contentFormat: "community_open_thread_or_ama",
        formatProb: 0.91,
        standalone: 0.12,
        promo: 0.02,
        seo: 0.02,
        substantive: 0.4,
        depth: 0.4,
      }),
      { hasSummary: false }
    );
    assert.equal(openThreadMetaOnly.triageAction, "suppress_from_discover");

    // Classifieds / job board suppresses cleanly
    const classifiedsEval = evaluateDiscoverArticleJevAnswers(
      makeEssayAnswers({
        contentFormat: "classifieds_or_job_board",
        formatProb: 0.93,
        standalone: 0.09,
        depth: 0.3,
      }),
      { hasSummary: true }
    );
    assert.equal(classifiedsEval.triageAction, "suppress_from_discover");

    // Legitimate standalone essay passes with high compositeScore
    const realEssayEval = evaluateDiscoverArticleJevAnswers(
      makeEssayAnswers({
        contentFormat: "standalone_essay_or_report",
        formatProb: 0.95,
        standalone: 0.96,
        promo: 0.03,
        seo: 0.02,
        substantive: 0.94,
        depth: 2.75,
      }),
      { hasSummary: true }
    );
    assert.equal(realEssayEval.triageAction, "pass");
    assert.ok(realEssayEval.compositeScore >= 0.85);
    assert.equal(realEssayEval.primaryTopic, "science");
    assert.deepEqual(realEssayEval.secondaryTopics, ["philosophy"]);
  });

  it("never returns triageAction 'pass' when the Jev API fails — fails closed with 'unassessed'", async () => {
    const failingBinding = {
      async run() {
        throw new Error("502 upstream gateway error");
      },
    };
    const failed = await classifyDiscoverArticleWithJev(
      { AI: failingBinding },
      {
        title: "Open Thread 463",
        summary: "This is the weekly visible open thread. Post about anything you want.",
        source_name: "Astral Codex Ten",
        source_domain: "astralcodexten.com",
      }
    );
    assert.equal(failed.ok, false);
    assert.equal(failed.triageAction, "unassessed");

    const unconfigured = await classifyDiscoverArticleWithJev(undefined, {
      title: "Test Essay",
      summary: "Substantive longform text covering macroeconomics and trade.",
      source_name: "Aeon",
      source_domain: "aeon.co",
    });
    assert.equal(unconfigured.ok, false);
    assert.equal(unconfigured.triageAction, "unassessed");
  });

  it("handles HTTP 529 Overloaded with backoff retry and enforces privacy guard", async () => {
    const priv = await callJevSystemOne(
      { TYPESAFE_API_KEY: "ts_test" },
      { email: "reader@example.com", title: "Private Note" },
      { q: { type: "noul", instructions: "Test?" } }
    );
    assert.equal(priv.ok, false);
    assert.equal(priv.unavailableReason, "privacy_violation");

    const originalFetch = globalThis.fetch;
    let attempts = 0;
    globalThis.fetch = async () => {
      attempts += 1;
      if (attempts === 1) {
        return new Response("Overloaded", { status: 529, headers: { "Retry-After": "0" } });
      }
      return Response.json({
        model: "jev-1.14.0",
        answers: { ok_q: { type: "noul", noul: 0.91 } },
        usage: { input_tokens: 120, output_tokens: 0 },
      });
    };
    try {
      const recovered = await callJevSystemOne(
        { TYPESAFE_API_KEY: "ts_test" },
        { title: "Clean public essay" },
        { ok_q: { type: "noul", instructions: "Is this clean?" } },
        { maxRetries: 1 }
      );
      assert.equal(recovered.ok, true);
      assert.equal(attempts, 2);

      // When all retries return 529, surfaces unavailableReason = "overloaded"
      globalThis.fetch = async () => new Response("Overloaded", { status: 529 });
      const exhausted = await callJevSystemOne(
        { TYPESAFE_API_KEY: "ts_test" },
        { title: "Clean public essay" },
        { ok_q: { type: "noul", instructions: "Is this clean?" } },
        { maxRetries: 0 }
      );
      assert.equal(exhausted.ok, false);
      assert.equal(exhausted.httpStatus, 529);
      assert.equal(exhausted.unavailableReason, "overloaded");
    } finally {
      globalThis.fetch = originalFetch;
    }
  });

  it("classifyDiscoverArticleBatchWithJev audits 10 articles in 1 Jev call and scales past 24 items with zero cap", async () => {
    const bucket = makeMemoryR2Bucket();
    const bindingCalls = [];
    const mockAiBinding = {
      async run(model, inputs, options) {
        bindingCalls.push({ model, inputs, options });
        const articles = inputs?.state?.articles || {};
        const answers = {};
        for (const [key, art] of Object.entries(articles)) {
          const titleLower = String(art.title || "").toLowerCase();
          const isOpenThread = titleLower.includes("open thread");
          const isClassifieds = titleLower.includes("classifieds");
          const base = isOpenThread
            ? makeEssayAnswers({
                contentFormat: "community_open_thread_or_ama",
                formatProb: 0.96,
                standalone: 0.05,
                substantive: 0.65,
                depth: 0.4,
              })
            : isClassifieds
              ? makeEssayAnswers({
                  contentFormat: "classifieds_or_job_board",
                  formatProb: 0.95,
                  standalone: 0.07,
                  depth: 0.3,
                })
              : makeEssayAnswers({
                  contentFormat: "standalone_essay_or_report",
                  formatProb: 0.94,
                  standalone: 0.95,
                  depth: 2.6,
                });
          for (const [qName, ans] of Object.entries(base)) {
            answers[`${key}_${qName}`] = ans;
          }
        }
        return {
          model: "jev-1.14.0",
          answers,
          usage: { input_tokens: 2400, output_tokens: 0 },
        };
      },
    };

    // 1. 10 articles -> 1 single Jev request
    const tenItems = [
      {
        title: "Open Thread 463",
        summary:
          "This is the weekly visible open thread. Post about anything you want, ask random questions, whatever. Also: Our World In Data is looking for a new writer.",
        source_name: "Astral Codex Ten",
        source_domain: "astralcodexten.com",
      },
      {
        title: "ACX Classifieds Fall 2026",
        summary: "Job listings, roommate ads, and community announcements for readers.",
        source_name: "Astral Codex Ten",
        source_domain: "astralcodexten.com",
      },
      ...Array.from({ length: 8 }, (_, idx) => ({
        title: `Substantive Essay ${idx + 1}: The Open-Source AI Revolution`,
        summary: `Deep technical analysis ${idx + 1} examining open-weight model architecture, benchmarks, and inference economics.`,
        source_name: "Quanta Magazine",
        source_domain: "quantamagazine.org",
      })),
    ];

    const res10 = await classifyDiscoverArticleBatchWithJev(
      { AI: mockAiBinding, CONTENT_BUCKET: bucket },
      tenItems
    );
    assert.equal(res10.requestCount, 1, "10 articles must be audited in ONE single Jev request");
    assert.equal(bindingCalls.length, 1);
    assert.deepEqual(bindingCalls[0].options.gateway.metadata, {
      action: "discover:jev_article_intel_batch",
      trigger: "system_discover_jev",
      surface: "edge_worker",
    });
    assert.ok(bindingCalls[0].inputs.questions.a0_timeliness_type);
    assert.equal(res10.enrichedCount, 10);
    assert.equal(res10.decisions[0].triageAction, "suppress_from_discover");
    assert.equal(res10.decisions[0].timelinessType, "timely_discussion");
    assert.equal(res10.decisions[0].contentFormat, "community_open_thread_or_ama");
    assert.equal(res10.decisions[1].triageAction, "suppress_from_discover");
    assert.equal(res10.decisions[1].contentFormat, "classifieds_or_job_board");
    assert.equal(res10.decisions[0].evidenceLevel, "excerpt");
    assert.equal(res10.decisions[0].answers.content_format.type, "choice");
    assert.equal(res10.decisions[0].inputTokens, 240);
    assert.equal(res10.decisions[0].modelId, "jev-1.14.0");
    assert.equal(typeof res10.decisions[0].requestCorrelationId, "string");
    assert.equal(res10.decisions[1].requestCorrelationId, res10.decisions[0].requestCorrelationId);
    for (let i = 2; i < 10; i += 1) {
      assert.equal(res10.decisions[i].triageAction, "pass");
      assert.equal(res10.decisions[i].contentFormat, "standalone_essay_or_report");
    }

    // 2. 35 articles (> old 24 cap) -> ALL 35 audited across 4 batched Jev requests
    bindingCalls.length = 0;
    const thirtyFiveItems = Array.from({ length: 35 }, (_, idx) => ({
      title: `Longform Investigation ${idx + 1}`,
      summary: `Original reporting and empirical evidence on grid storage and industrial policy number ${idx + 1}.`,
      source_name: "Works in Progress",
      source_domain: "worksinprogress.co",
    }));
    const res35 = await classifyDiscoverArticleBatchWithJev(
      { AI: mockAiBinding, CONTENT_BUCKET: bucket },
      thirtyFiveItems
    );
    assert.equal(res35.requestCount, 4, "35 articles should take ceil(35/10)=4 batched calls");
    assert.equal(res35.enrichedCount, 35, "100% of all 35 items must be audited with zero 24-item cap");
    const ledger = await readJevBudgetLedger({ CONTENT_BUCKET: bucket });
    assert.equal(ledger.calls, 5);
  });


  it("marks incomplete batch item answers as unassessed instead of persisting a partial audit", async () => {
    const bucket = makeMemoryR2Bucket();
    const mockAiBinding = {
      async run() {
        const answers = {};
        for (const [qName, ans] of Object.entries(makeEssayAnswers())) {
          if (qName !== "timeliness_type") answers[`a0_${qName}`] = ans;
        }
        return {
          model: "jev-1.14.0",
          answers,
          usage: { input_tokens: 1200, output_tokens: 0 },
        };
      },
    };

    const res = await classifyDiscoverArticleBatchWithJev(
      { AI: mockAiBinding, CONTENT_BUCKET: bucket },
      [{
        title: "Incomplete Answer Essay",
        summary: "A substantive essay summary with enough public metadata context.",
        source_name: "Example Review",
        source_domain: "example.org",
      }],
      { batchSize: 10 }
    );

    assert.equal(res.enrichedCount, 0);
    assert.equal(res.decisions[0].ok, false);
    assert.equal(res.decisions[0].triageAction, "unassessed");
    assert.equal(res.decisions[0].errorDetail, "missing_item_answers_in_batch");
  });

  it("rerankCandidatesWithJev packs shortlist into 1 request with atomic Nouls and rejects non-standalone threads", async () => {
    const bucket = makeMemoryR2Bucket();
    const calls = [];
    const mockAiBinding = {
      async run(model, inputs, options) {
        calls.push({ model, inputs, options });
        const candidates = inputs?.state?.candidates || {};
        const answers = {};
        for (const [key, cand] of Object.entries(candidates)) {
          const title = String(cand.title || "").toLowerCase();
          if (title.includes("open thread")) {
            answers[`rel_${key}`] = { type: "noul", noul: 0.85 };
            answers[`standalone_${key}`] = { type: "noul", noul: 0.08 };
          } else if (title.includes("consciousness")) {
            answers[`rel_${key}`] = { type: "noul", noul: 0.96 };
            answers[`standalone_${key}`] = { type: "noul", noul: 0.94 };
          } else {
            answers[`rel_${key}`] = { type: "noul", noul: 0.42 };
            answers[`standalone_${key}`] = { type: "noul", noul: 0.9 };
          }
        }
        return {
          model: "jev-1.14.0",
          answers,
          usage: { input_tokens: 900, output_tokens: 0 },
        };
      },
    };

    const candidates = [
      {
        id: "open-thread-463",
        canonical_url: "https://www.astralcodexten.com/p/open-thread-463",
        title: "Open Thread 463",
        summary: "This is the weekly visible open thread. Post about anything you want.",
        source_name: "Astral Codex Ten",
        topics: ["philosophy", "psychology"],
        jev_assessed: false,
      },
      {
        id: "other-essay",
        canonical_url: "https://example.com/other",
        title: "Shipping Containers and Global Trade",
        summary: "How intermodal containers transformed maritime logistics.",
        source_name: "Works in Progress",
        topics: ["economics"],
        jev_assessed: true,
        jev_composite_score: 0.86,
      },
      {
        id: "phil-essay",
        canonical_url: "https://aeon.co/essays/consciousness",
        title: "Consciousness and the Architecture of Memory",
        summary: "An inquiry into philosophical theories of mind and memory.",
        source_name: "Aeon",
        topics: ["philosophy", "psychology"],
        jev_assessed: false,
      },
    ];

    const res = await rerankCandidatesWithJev(
      {
        AI: mockAiBinding,
        CONTENT_BUCKET: bucket,
        DISCOVER_JEV_PERSONALIZED_RERANK: "true",
      },
      ["philosophy", "psychology"],
      candidates,
      8
    );

    assert.equal(res.usedJev, true);
    assert.equal(calls.length, 1, "Shortlist reranking must run in ONE single batched Jev call");
    // Already-assessed item `c1` should skip redundant `standalone_c1` question
    assert.equal("standalone_c0" in calls[0].inputs.questions, true);
    assert.equal("standalone_c1" in calls[0].inputs.questions, false);
    assert.equal("standalone_c2" in calls[0].inputs.questions, true);
    // Open Thread 463 must be rejected rather than boosted
    assert.equal(res.rejectedIds?.has("https://www.astralcodexten.com/p/open-thread-463"), true);
    assert.equal(
      res.ordered.some((c) => c.id === "open-thread-463"),
      false,
      "Non-standalone Open Thread must be filtered out of reranked candidates"
    );
    assert.equal(res.ordered[0].id, "phil-essay");
  });

  it("uses the conservative estimated input floor when the binding omits token usage", async () => {
    const bucket = makeMemoryR2Bucket();
    const mockAiBinding = {
      async run() {
        return {
          model: "jev-1.14.0",
          answers: {},
          usage: { input_tokens: 0, output_tokens: 0 },
        };
      },
    };

    const outcome = await callJevSystemOne(
      { AI: mockAiBinding, CONTENT_BUCKET: bucket },
      { safe_public_state: true },
      {
        is_safe: {
          type: "noul",
          instructions: "Is `safe_public_state` true?",
          criteria: { true: "It is true.", false: "It is false." },
        },
      },
      { estimatedInputTokens: 777, maxRetries: 0 }
    );

    assert.equal(outcome.ok, true);
    assert.equal(outcome.response?.usage.input_tokens, 777);
    const ledger = await readJevBudgetLedger({ CONTENT_BUCKET: bucket });
    assert.equal(ledger.input_tokens, 777);
    assert.equal(ledger.calls, 1);
    assert.ok(ledger.estimated_cost_usd > 0);
  });

  it("atomically retries budget ledger writes after losing an R2 compare-and-swap race", async () => {
    const bucket = makeCasMemoryR2Bucket({ failFirstWrite: true });
    const now = new Date("2026-12-10T12:00:00Z");

    const cost = await recordJevUsageBatch(
      { CONTENT_BUCKET: bucket },
      [{ input_tokens: 100, output_tokens: 4 }],
      now
    );

    assert.ok(cost > 0);
    const ledger = await readJevBudgetLedger({ CONTENT_BUCKET: bucket }, now);
    assert.equal(ledger.input_tokens, 100, "the retried write must apply the paid usage exactly once");
    assert.equal(ledger.output_tokens, 4);
    assert.equal(ledger.calls, 1);
  });

  it("retries a transient throttled ledger write before recording usage exactly once", async () => {
    const bucket = makeCasMemoryR2Bucket({ throwFirstWrite: true });
    const now = new Date("2026-12-10T12:00:00Z");

    await recordJevUsageBatch(
      { CONTENT_BUCKET: bucket },
      [{ input_tokens: 100, output_tokens: 0 }],
      now
    );

    const ledger = await readJevBudgetLedger({ CONTENT_BUCKET: bucket }, now);
    assert.equal(ledger.input_tokens, 100);
    assert.equal(ledger.calls, 1);
  });

  it("does not double-count usage when a committed ledger write acknowledgement is lost", async () => {
    const bucket = makeCasMemoryR2Bucket({ commitThenThrowFirstWrite: true });
    const now = new Date("2026-12-10T12:00:00Z");

    await recordJevUsageBatch(
      { CONTENT_BUCKET: bucket },
      [{ input_tokens: 100, output_tokens: 0 }],
      now
    );

    const ledger = await readJevBudgetLedger({ CONTENT_BUCKET: bucket }, now);
    assert.equal(ledger.input_tokens, 100, "the committed write must be recognized idempotently on retry");
    assert.equal(ledger.calls, 1);
    assert.equal(ledger.write_ids.length, 1);

    await recordJevUsageBatch(
      { CONTENT_BUCKET: bucket },
      [{ input_tokens: 100, output_tokens: 0 }],
      now
    );
    const afterIndependentBatch = await readJevBudgetLedger({ CONTENT_BUCKET: bucket }, now);
    assert.equal(
      afterIndependentBatch.input_tokens,
      200,
      "an independently identical usage batch must still be recorded separately"
    );
    assert.equal(afterIndependentBatch.calls, 2);
  });

  it("degrades optional personalized reranking instead of failing the feed when the ledger is unreadable", async () => {
    const corruptBucket = {
      async get() {
        return {
          async json() {
            throw new Error("simulated_r2_read_failure");
          },
        };
      },
      async put() {
        throw new Error("unreachable");
      },
    };
    const candidates = [
      {
        id: "essay-1",
        canonical_url: "https://example.com/essay-1",
        title: "A real essay",
        summary: "Substantive long-form analysis.",
        source_name: "Example",
        topics: ["philosophy"],
      },
    ];

    const result = await rerankCandidatesWithJev(
      {
        AI: { async run() { throw new Error("must not be called"); } },
        CONTENT_BUCKET: corruptBucket,
        DISCOVER_JEV_PERSONALIZED_RERANK: "true",
      },
      ["philosophy"],
      candidates,
      8
    );

    assert.equal(result.usedJev, false);
    assert.equal(result.reason, "budget_ledger_unavailable");
    assert.deepEqual(result.ordered, candidates);
  });

  it("does not retry or duplicate a paid upstream call when ledger accounting fails", async () => {
    const store = new Map();
    let bindingCalls = 0;
    const failingBucket = {
      async get() {
        return null;
      },
      async put() {
        throw new Error("simulated_r2_write_failure");
      },
    };
    const mockAiBinding = {
      async run() {
        bindingCalls += 1;
        return {
          model: "jev-1.14.0",
          answers: {},
          usage: { input_tokens: 120, output_tokens: 0 },
        };
      },
    };

    const outcome = await callJevSystemOne(
      { AI: mockAiBinding, CONTENT_BUCKET: failingBucket },
      { safe_public_state: true },
      {
        is_safe: {
          type: "noul",
          instructions: "Is `safe_public_state` true?",
          criteria: { true: "It is true.", false: "It is false." },
        },
      },
      { maxRetries: 2 }
    );

    assert.equal(outcome.ok, false);
    assert.match(outcome.errorDetail || "", /jev_budget_ledger_write_failed/);
    assert.equal(bindingCalls, 1, "budget storage failure must not be mistaken for a retryable upstream error");
    assert.equal(store.size, 0);
  });

  it("fails closed instead of resetting a corrupt monthly budget ledger", async () => {
    const bucket = makeMemoryR2Bucket();
    const key = `discover/jev-budget/v1/${new Date().toISOString().slice(0, 7)}.json`;
    bucket.store.set(key, "not-json");

    await assert.rejects(
      recordJevUsageBatch({ CONTENT_BUCKET: bucket }, [{ input_tokens: 10, output_tokens: 0 }]),
      /jev_budget_ledger_corrupt/
    );
  });
});

it("offers 24 subjects and keeps the most probable two supported secondary topics", async () => {
  const { JEV_DISCOVER_TOPIC_CRITERIA: definitions } = await import("../jev.ts");
  assert.equal(Object.keys(definitions).length, 24);
  assert.ok(definitions.politics && definitions.world && definitions.finance && definitions.health);
  const classify = noul => evaluateDiscoverArticleJevAnswers({
    fits_canonical_topic: { type: "noul", noul },
    primary_topic: { type: "choice", choice: "economics", probabilities:
      { economics: 0.37, politics: 0.25, world: 0.27, finance: 0.11 } },
  }, { hasSummary:true });
  assert.equal(classify(.93).primaryTopic, "economics");
  assert.deepEqual(classify(.93).secondaryTopics, ["world", "politics"]);
  assert.deepEqual(classify(.2).secondaryTopics, []);
  assert.equal(classify(.2).primaryTopic, undefined);
});

it("author and Discover classifications never inherit each other's attribution or article text", async () => {
  const bucket = makeMemoryR2Bucket();
  const observed = [];
  const env = {
    CONTENT_BUCKET: bucket,
    AI: { async run(_model, input, options) {
      observed.push([input.state.sequence, options.gateway.metadata]);
      return { model: "jev-1.14.0", answers: {}, usage: { input_tokens: 51, output_tokens: 0 } };
    } },
  };
  const expected = [];
  for (const mode of [0, 1, 1, 2, 0, 2, 1]) {
    const sequence = expected.length;
    const scope = [
      { action: "discover:jev_system_one", trigger: "system_discover_jev" },
      { action: "authors:jev_identity", trigger: "system_author_enrichment" },
      { action: "authors:jev_attribution", trigger: "system_author_enrichment" },
    ][mode];
    const outcome = await callJevSystemOne(env, { sequence, title: "Synthetic title " + sequence }, {
      is_article: { type: "noul", instructions: "Is this an article?", criteria: { true: "yes", false: "no" } },
    }, { maxRetries: 0, estimatedInputTokens: 51, ...(mode ? scope : {}) });
    assert.equal(outcome.ok, true);
    expected.push([sequence, { ...scope, surface: "edge_worker" }]);
  }
  assert.deepEqual(observed, expected);
});

it("monthly usage totals are independent of batch boundaries and lost acknowledgements", async () => {
  const rows = Array.from({ length: 27 }, (_, i) => ({ input_tokens: 1000 * (i + 1), output_tokens: i % 3 }));
  const day = new Date("2026-11-30T23:59:59Z");
  for (const width of [1, 2, 9, 10, 27]) {
    const bucket = makeMemoryR2Bucket();
    const put = bucket.put.bind(bucket);
    let loseNext = true;
    bucket.put = async (...args) => {
      const reply = await put(...args);
      if (loseNext) { loseNext = false; throw new Error("lost usage acknowledgement"); }
      return reply;
    };
    const env = { CONTENT_BUCKET: bucket };
    for (let i = 0; i < rows.length; i += width) {
      loseNext = true;
      await recordJevUsageBatch(env, rows.slice(i, i + width), day);
    }
    const ledger = await readJevBudgetLedger(env, day);
    assert.equal(ledger.input_tokens, rows.reduce((sum, row) => sum + row.input_tokens, 0));
    assert.equal(ledger.output_tokens, rows.reduce((sum, row) => sum + row.output_tokens, 0));
    assert.ok(ledger.estimated_cost_usd > 0);
    const next = new Date(day.getTime() + 1000);
    assert.equal((await readJevBudgetLedger(env, next)).input_tokens, 0);
    await recordJevUsageBatch(env, [rows[0]], next);
    assert.equal((await readJevBudgetLedger(env, day)).input_tokens, ledger.input_tokens);
    assert.equal((await readJevBudgetLedger(env, next)).input_tokens, rows[0].input_tokens);
  }
});
