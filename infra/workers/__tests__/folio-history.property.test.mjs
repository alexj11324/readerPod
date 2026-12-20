import assert from "node:assert/strict";
import test from "node:test";
import {
  ArticleSummarySchema,
  CleanFolioAnswerMarkdownSchema,
  isCompleteSummaryMarkdown,
  summaryBulletsToMarkdown,
  visibleChatAnswerFromPartial,
  visibleSummaryMarkdownFromPartial,
} from "../ai/schemas.ts";

const claims = [
  "99% of traffic crosses these links.",
  "3.14 is an approximation of pi.",
  "2026 年的观测覆盖了所有地区。",
  "10,000 readers took part in the survey.",
  "1.2 万名读者参与了调研。",
];

test("a stored summary needs four or five visible takeaways in any order", () => {
  for (const newline of ["\n", "\r\n"]) {
    for (let size = 0; size <= 7; size++) {
      const lines = Array.from({ length: size }, (_, i) => "- " + claims[i % claims.length]);
      assert.equal(isCompleteSummaryMarkdown(lines.join(newline)), size === 4 || size === 5);
      for (let index = 0; index < size; index++) {
        for (const blank of ["", " 1、  ", "\t", "\u200b", "\u0000", "\ufe0f", " [[p1]]"]) {
          assert.equal(isCompleteSummaryMarkdown(lines.with(index, "- " + blank).join(newline)), false);
        }
      }
    }
  }
  for (const value of [null, undefined, [], {}, "Unformatted conclusion"]) {
    assert.equal(isCompleteSummaryMarkdown(value), false);
  }
});

test("list markers disappear without stripping numeric claims or changing bullet order", () => {
  for (const marker of ["", "- ", "* ", "• ", "1. ", "12) ", "1、", "21、 "]) {
    for (let start = 0; start < claims.length; start++) {
      for (const length of [4, 5]) {
        const ordered = [...claims.slice(start), ...claims.slice(0, start)].slice(0, length);
        const bullets = ordered.map((text, index) => index % 2 ? "  " + marker + text : marker + text);
        const expected = ordered.map(text => "- " + text).join("\n");
        assert.equal(ArticleSummarySchema.safeParse({ bullets }).success, true);
        assert.equal(summaryBulletsToMarkdown(bullets), expected);
        assert.equal(visibleSummaryMarkdownFromPartial({ bullets }), expected);
        assert.equal(summaryBulletsToMarkdown(expected.split("\n")), expected);
      }
    }
  }
});

test("partial Folio answers and summary bullets hold citation and control fragments at every cut", () => {
  const markers = ["[[p4]]", "<<<FOLLOW_UPS>>>", ">>>", "blk_v1_0001_ab", "seg_v17_420_b",
    "[1]", "[23, 91]", "[1、 3]", "[7; 8]"];
  for (const text of ["A complete sentence.", "已经确认的句子。", "Les données 📚."]) {
    for (const marker of markers) {
      const contaminated = text + " " + marker;
      assert.equal(CleanFolioAnswerMarkdownSchema.safeParse(contaminated).success, false);
      for (let position = 0; position < claims.length; position++) {
        const bullets = claims.with(position, contaminated);
        assert.equal(ArticleSummarySchema.safeParse({ bullets }).success, false);
      }
      for (let stop = 1; stop <= marker.length; stop++) {
        const answerMarkdown = text + " " + marker.slice(0, stop);
        assert.equal(visibleChatAnswerFromPartial({ answerMarkdown }), text + " ", answerMarkdown);
        assert.equal(visibleSummaryMarkdownFromPartial({ bullets: [answerMarkdown] }), "- " + text);
      }
    }
  }
});

test("array indices inside code become visible only when the span closes", () => {
  const tick = String.fromCharCode(96);
  for (const fence of [tick, tick.repeat(2)]) {
    for (const index of ["0", "17", "1024"]) {
      const literal = "items[" + index + "]";
      const fragment = fence + literal + fence;
      for (let stop = 1; stop < fragment.length; stop++) {
        const answerMarkdown = "Read " + fragment.slice(0, stop);
        assert.equal(visibleChatAnswerFromPartial({ answerMarkdown }), "Read ");
      }
      const answerMarkdown = "Read " + fragment + " for the first result.";
      assert.equal(visibleChatAnswerFromPartial({ answerMarkdown }), answerMarkdown);
      assert.ok(CleanFolioAnswerMarkdownSchema.safeParse(answerMarkdown).success);
      assert.equal(CleanFolioAnswerMarkdownSchema.safeParse("Read " + literal).success, false);
    }
  }
});
