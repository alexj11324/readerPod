import assert from "node:assert/strict";
import test from "node:test";

import { formatMarkdownToContentBlocks } from "../apify.ts";
import { parseMarkdownToCanonicalDocument, stripHtmlCommentsSafely } from "../markdown-content.ts";

const tick = String.fromCharCode(96);
const page = "https://example.org/learn-html";
const comments = ["<!-- an editorial note -->", "<!-- 隐藏的说明 --!>", "<!-- line 1\nline 2 -->", "<!---->"];

test("editorial comments between paragraphs never change visible text or link ranges", () => {
  const parts = ["**引言**", "Here is a [link](https://example.org).", "Café 🗞️", "最后一段"];
  const clean = parts.join("\n\n");
  const expected = parseMarkdownToCanonicalDocument(clean).blocks;
  for (let start = 0; start < comments.length; start++) {
    for (let count = 1; count <= comments.length; count++) {
      const notes = [...comments.slice(start), ...comments.slice(0, start)].slice(0, count).join("");
      for (let index = 0; index <= parts.length; index++) {
        const marked = parts.map((part, i) => (i === index ? notes : "") + part).join("\n\n")
          + (index === parts.length ? notes : "");
        const stripped = stripHtmlCommentsSafely(marked);
        assert.equal(stripped, clean);
        assert.deepEqual(parseMarkdownToCanonicalDocument(stripped).blocks, expected);
      }
    }
  }
});

test("inline HTML examples survive alongside removable editorial comments", () => {
  for (const width of [1, 2, 3]) {
    const marker = tick.repeat(width);
    for (const literal of ["<!-- label -->", "-->", "--!>", "<!--", "<!-- 中文 -->"]) {
      const visible = "Use " + marker + literal + marker + " to document this example.";
      for (const note of comments) {
        const source = "Opening. " + note + visible + note + " Closing.";
        const expected = "Opening. " + visible + " Closing.";
        assert.equal(stripHtmlCommentsSafely(source), expected);
        const [paragraph] = formatMarkdownToContentBlocks(source, page);
        const span = paragraph.rich_spans.find(s => s.kind === "code");
        assert.equal(paragraph.plain_text.slice(span.start, span.end), literal);
      }
    }
  }
});

test("block code retains literal comment syntax and surrounding prose still gets cleaned", () => {
  for (const literal of ["<!-- visible HTML -->", "x --> y", "<!--", "<!-- 中文 --!>"]) {
    for (const marker of [tick.repeat(3), "~~~~", ""]) {
      const example = marker ? marker + "html\n" + literal + "\n" + marker : "    " + literal;
      const source = "Before<!-- drop -->.\n\n" + example + "\n\nAfter<!-- drop -->.";
      assert.equal(stripHtmlCommentsSafely(source), "Before.\n\n" + example + "\n\nAfter.");
      const blocks = formatMarkdownToContentBlocks(source, page);
      assert.deepEqual(blocks.map(b => b.plain_text.trim()), ["Before.", literal, "After."]);
    }
  }
});

test("code is local to its paragraph, list, quote or table row even with repeated delimiters", () => {
  const note = "<!-- remove -->";
  const code = tick + "<!-- literal -->" + tick;
  const cases = [
    ["A " + tick + "\n\n" + note + " B " + tick, "A " + tick + "\n\n B " + tick],
    ["- " + code + note, "- " + code],
    ["> " + code + note, "> " + code],
    ["> ~~~html\n> <!-- literal -->\n> ~~~\n\n" + note, "> ~~~html\n> <!-- literal -->\n> ~~~\n\n"],
    ["| A | B |\n|---|---|\n| " + code + " | " + note + " |", "| A | B |\n|---|---|\n| " + code + " |  |"],
    ["Hello <!--unfinished", "Hello unfinished"],
    ["start-->end--!>", "startend"],
    ["front<!--note-->中<!--末--!>end", "front中end"],
    ["正文" + note.repeat(2000) + " done.", "正文 done."],
  ];
  for (const [source, expected] of cases) {
    assert.equal(stripHtmlCommentsSafely(source), expected);
    assert.equal(stripHtmlCommentsSafely(source.replaceAll("\n", "\r\n")), expected.replaceAll("\n", "\r\n"));
  }
});
