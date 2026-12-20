import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import test from "node:test";

import { formatMarkdownToContentBlocks } from "../apify.ts";
import { extractArticleFromHtml, handleWebExtract } from "../extract.ts";
import { htmlToCanonicalMarkdown, parseMarkdownToCanonicalDocument } from "../markdown-content.ts";

const fixture = readFileSync(new URL("./fixtures/wechat-official-account.html", import.meta.url), "utf8");
const source = "https://mp.weixin.qq.com/s/wechat-paragraphs";
const link = "https://journal.example/reports?vol=2";

async function roundTrip(prose, expected) {
  const page = fixture.replace('<div id="js_content">', '<div id="js_content"><p>' + prose + "</p>");
  const article = await extractArticleFromHtml(page, source);
  // Reopen the saved body using only what a reader actually receives.
  const reopened = parseMarkdownToCanonicalDocument(article.markdown_body, article.sidecar);
  const original = article.blocks.find(block => block.plain_text.startsWith("📖"));
  assert.ok(original);
  assert.equal(original.plain_text, expected);
  const saved = reopened.blocks.find(block => block.locator_id === original.locator_id);
  assert.ok(saved);
  assert.equal(saved.plain_text, expected);
  assert.deepEqual(saved.rich_spans, original.rich_spans || []);
  assert.deepEqual(article.authors, ["晚点LatePost · 林晴"]);
  assert.deepEqual(article.blocks.filter(block => block.media_ref).map(block => block.media_ref),
    ["https://mmbiz.qpic.cn/mmbiz_jpg/editorial-chart-2026/640?wx_fmt=jpeg"]);
  return saved;
}

for (const gap of ["", " ", "\n", " \r\n\t", " <span></span> "]) {
  test("WeChat inline splits preserve the saved text and linked characters across " + JSON.stringify(gap), async () => {
    for (const phrase of ["国际研究", "學術論文", "よみもの", "读书，写作"]) {
      const tail = "中的长文 Test Reader 2.0 仍保留完整链接。";
      for (let cut = 1; cut < phrase.length; cut++) {
        const prefix = "<span>" + phrase.slice(0, cut) + "</span>" + gap +
          "<span><span>" + phrase.slice(cut) + "</span></span>";
        const anchor = '<a href="' + link + '"><span>报</span>' + gap + "<span>告</span></a>";
        const body = await roundTrip("📖" + prefix + gap + anchor + gap + tail, "📖" + phrase + "报告" + tail);
        const links = body.rich_spans.filter(span => span.kind === "link");
        assert.equal(links.length, 1);
        assert.equal(links[0].href, link);
        assert.equal(body.plain_text.slice(links[0].start, links[0].end), "报告");
      }
    }
  });
}

test("literal examples, authored spaces and English words stay intact on reopening WeChat articles", async () => {
  const block = await roundTrip(
    "📖<span>新</span> <span>闻</span> <span>Reader</span> <span>Pod</span> 保留 <code>甲 乙</code> 与 年 月。",
    "📖新闻 Reader Pod 保留 甲 乙 与 年 月。",
  );
  const code = block.rich_spans.find(span => span.kind === "code");
  assert.equal(block.plain_text.slice(code.start, code.end), "甲 乙");
});

test("explicit nonbreaking spaces, paragraph boundaries and unrelated publishers stay separate", async () => {
  await roundTrip("📖<span>姓</span>&nbsp;<span>名</span>和英文 full name", "📖姓\u00a0名和英文 full name");
  await roundTrip("📖<span>国 </span> \n <span> 际</span>研 究<br>下一行", "📖国际研 究\n下一行");
  const html = "<p><span>文</span> <span>字</span></p><p>下一段</p>";
  const normal = htmlToCanonicalMarkdown(html, "https://journal.example/");
  assert.deepEqual(normal.blocks.map(block => block.plain_text), ["文 字", "下一段"]);
  const normalized = htmlToCanonicalMarkdown(html, source, { tightenCjkSpacing: true });
  const reopened = parseMarkdownToCanonicalDocument(normalized.markdown_body, normalized.sidecar);
  assert.deepEqual(reopened.blocks.map(block => block.plain_text), ["文字", "下一段"]);
});

test("a link and emphasis keep their exact ranges on both sides of a styled Chinese run", async () => {
  for (const tag of ["b", "strong", "em", "i"]) {
    const block = await roundTrip(
      "📖本 <" + tag + ">文</" + tag + "> 提到 <a href='" + link + "'>小 说</a> 摘要。",
      "📖本文提到小 说摘要。",
    );
    assert.deepEqual(block.rich_spans.map(s => [s.kind, block.plain_text.slice(s.start, s.end)]), [
      [tag === "i" || tag === "em" ? "italic" : "bold", "文"], ["link", "小 说"],
    ]);
  }
});

for (const transport of ["direct", "provider"]) {
  test(transport + " Markdown keeps authored spaces in prose, code and linked text", async t => {
    const url = "https://journal.example/reference.md";
    const labels = ["年 月 日", "簡 體", "か な", "第 一 部"];
    const examples = labels.map(label => "📖" + label + " 中的 `" + label + "` 示例 [" + label + "](" + link + ")。");
    const markdown = examples.join("\n\n") + "\n\n" + "Sample paragraph for an imported journal article. ".repeat(36);
    let groups;
    if (transport === "direct") {
      t.mock.method(globalThis, "fetch", async () =>
        new Response(markdown, { headers: { "Content-Type": "text/markdown; charset=utf-8" } }));
      const result = await handleWebExtract(new Request("https://readerpod.example/v1/extract", {
        method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify({ url }),
      }), {});
      assert.equal(result.status, 200);
      const article = await result.json();
      assert.equal(article.extractor_provider, "direct_markdown");
      groups = [article.blocks, parseMarkdownToCanonicalDocument(article.markdown_body, article.sidecar).blocks];
    } else {
      groups = [formatMarkdownToContentBlocks(markdown, url)];
    }
    for (const blocks of groups) {
      const paragraphs = blocks.filter(block => block.plain_text.startsWith("📖"));
      assert.equal(paragraphs.length, labels.length);
      for (const [index, label] of labels.entries()) {
        const block = paragraphs[index];
        assert.equal(block.plain_text, "📖" + label + " 中的 " + label + " 示例 " + label + "。");
        for (const kind of ["code", "link"]) {
          const span = block.rich_spans.find(span => span.kind === kind);
          assert.equal(block.plain_text.slice(span.start, span.end), label);
          if (kind === "link") assert.equal(span.href, link);
        }
      }
    }
  });
}
