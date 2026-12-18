import assert from 'node:assert/strict';
import test from 'node:test';
import {extractArticleFromHtml, handleWebExtract} from "../extract.ts";
import {handleLiveBlockTranslation} from "../index.ts";
import {
  parseMarkdownToCanonicalDocument,
  htmlToCanonicalMarkdown,
  convertLegacyBlocksToMarkdown,
  verifyMarkdownMarkerIntegrity,
} from '../markdown-content.ts';
const base='https://publisher.example/posts/table';
const href='https://destination.example/full?edition=2';
const makeTable = (doc) => {
  const t=doc.blocks.filter((b)=>b.block_type==='table');
  assert.equal(t.length,1);
  return t[0];
};
const project=(markdown,sidecar=null)=>parseMarkdownToCanonicalDocument(markdown,sidecar,{baseUrl:base});
const gfm='| 名称🙂 | 引用 | 描述 |\n| :--- | ---: | :---: |\n| 甲\\|乙 | 见🙂[资料🙂…]('+href+') | 样例\\|尾 |\n| 第二 | **重点** | 终 |\n';
const paragraph='<p>'+('Synthetic article baseline text for regular HTML reader extraction. '.repeat(20))+'</p>';
const html='<article>'+paragraph+'<table><thead><tr><th>名称🙂</th><th>引用</th><th>描述</th></tr></thead><tbody><tr><td>甲|乙</td><td>见🙂<a href="'+href+'">资料🙂…</a></td><td>样例|尾</td></tr><tr><td>第二</td><td><b>重点</b></td><td>终</td></tr></tbody></table>'+paragraph+'</article>';
const expectedCells=[{row:1,column:1,links:[{id:'r1c1a0',start:3,end:8,href}]}];
function checkPlainTable(t){
  assert.deepEqual(t.media_meta.headers,['名称🙂','引用','描述']);
  assert.deepEqual(t.media_meta.rows,[['甲|乙','见🙂资料🙂…','样例|尾'],['第二','重点','终']]);
}
test('canonical GFM table preserves geometry, escaped pipes, CJK and offsets',()=>{
  const t=makeTable(project(gfm));checkPlainTable(t);
  assert.deepEqual(t.media_meta.alignments,['left','right','center']);
  assert.deepEqual(t.media_meta.cell_links_v1,expectedCells);
  const link=t.media_meta.cell_links_v1[0].links[0];
  assert.equal(t.media_meta.rows[0][1].slice(link.start,link.end),'资料🙂…');
  assert.deepEqual(t.rich_spans,[]);
});
test('normal rectangular HTML converter preserves the same literal cell and link',()=>{
  const d=htmlToCanonicalMarkdown(html,base);
  const t=makeTable(d);
  checkPlainTable(t);
  assert.deepEqual(t.media_meta.cell_links_v1,expectedCells);
  assert.deepEqual(makeTable(project(d.markdown_body,d.sidecar)).media_meta,t.media_meta);
});
test('stale sidecar cannot inject table links or override exact rows, and source replay is stable',()=>{
  const doc=project(gfm), input=structuredClone(doc.sidecar);
  const t=input.blocks.find(b=>b.block_type==='table');
  t.media_meta={headers:['Fake'],rows:[['replaced']],alignments:[],cell_links_v1:[{row:1,column:1,links:[{id:'r1c1a0',start:0,end:3,href:'https://wrong.example/'}]}]};
  t.rich_spans=[{kind:'link',start:0,end:3,href:'https://wrong.example/'}];
  const replay=makeTable(project(gfm,input)); checkPlainTable(replay);
  assert.deepEqual(replay.media_meta.cell_links_v1,expectedCells);
  assert.deepEqual(replay.rich_spans,[]);
  assert.equal(replay.locator_id,makeTable(doc).locator_id);
  Object.assign(t,{block_type:'cover',level:4,media_ref:'https://wrong.example/image.png'});
  const same=makeTable(project(gfm,input));
  assert.equal(same.level,null); assert.equal(same.media_ref,null);
  assert.deepEqual(same.media_meta,replay.media_meta);
});
test('table href comes only from valid HTTP(S) anchors, not pasted ellipsis, credentials or mailto',()=>{
  const g='| 表头 | 内容 |\n| --- | --- |\n| 参考 | 资料🙂… [危险](javascript:void(0)) [邮件](mailto:reader@example.org) [账户](https://name:secret@destination.example) |';
  const t=makeTable(project(g)); assert.equal(t.media_meta.cell_links_v1,undefined);
  assert.match(t.media_meta.rows[0][1],/资料🙂…/u);
});
test('table source anchor identity is cell-local even for repeated labels and different destinations',()=>{
  const d=project('| [同名](https://one.example/a) | C |\n| --- | --- |\n| [同名](https://two.example/b) | [同名](https://one.example/a) [同名](https://two.example/b) |');
  const links=makeTable(d).media_meta.cell_links_v1;
  assert.deepEqual(links.map(c=>c.links.map(a=>[a.id,a.href])),[
    [['r0c0a0','https://one.example/a']],[['r1c0a0','https://two.example/b']],
    [['r1c1a0','https://one.example/a'],['r1c1a1','https://two.example/b']],
  ]);
});
test("legacy table cells remain literal text, even when they look like Markdown", () => {
  const rows = [["甲 | 乙", "[资料🙂…](https://destination.example/full?edition=2)", "&copy; <b>保留</b>"]];
  const headers = ["标签", "说明", "实体"];
  const alignments = ["left", "right", "center"];
  const result = convertLegacyBlocksToMarkdown([{
    locator_id: "legacy-table", block_type: "table", plain_text: "", media_meta: { headers, rows, alignments },
  }]);
  const table = makeTable(result);
  assert.equal(table.locator_id, "legacy-table");
  assert.deepEqual(table.media_meta, { headers, rows, alignments });
  assert.deepEqual(table.rich_spans, []);
  const again = makeTable(project(result.markdown_body, result.sidecar));
  assert.deepEqual(again.media_meta, table.media_meta);
});

test("actual extract DTO and R2 v6 replay keep canonical sidecar and support legacy absence", async (t) => {
  const storage = new Map();
  const bucket = {
    async get(key) {
      if (!storage.has(key)) return null;
      return { json: async () => structuredClone(storage.get(key)) };
    },
    async put(key, raw) {
      assert.equal(typeof raw, "string");
      storage.set(key, JSON.parse(raw));
    },
  };
  const articleUrl = "https://publisher.example/posts/table.md";
  const source = "# Synthetic table guide\n\n" + "Long publisher paragraph included in the isolated fixture. ".repeat(47)
    + "\n\n" + gfm + "\nExtra details for the reading example.\n";
  const origin = t.mock.method(globalThis, "fetch", async (request) => {
    assert.equal(typeof request === "string" ? request : request.url, articleUrl);
    return new Response(source, {headers:{"Content-Type":"text/markdown;charset=utf-8"}});
  });
  const makeReq = () => new Request("https://readerpod.example/v1/extract", {
    method:"POST",headers:{"Content-Type":"application/json"},body:JSON.stringify({url:articleUrl}),
  });
  const response = await handleWebExtract(makeReq(), {CONTENT_BUCKET:bucket});
  assert.equal(response.status, 200);
  assert.equal(response.headers.get("X-ReaderPod-Cache"), "MISS");
  const wire = await response.json();
  assert.equal(wire.content_format,"markdown_v1");
  assert.equal(wire.extractor_provider,"direct_markdown");
  const table = makeTable(wire);
  checkPlainTable(table);
  assert.deepEqual(table.media_meta.cell_links_v1,expectedCells);
  assert.deepEqual(wire.sidecar.blocks.find(b=>b.block_type==="table").media_meta,table.media_meta);
  assert.deepEqual(makeTable(project(wire.markdown_body,wire.sidecar)).media_meta,table.media_meta);
  assert.equal(origin.mock.callCount(),1);
  const cacheKey = [...storage.keys()].find(k=>k.startsWith("cache/extract/v6/"));
  assert.ok(cacheKey);
  const loaded = await handleWebExtract(makeReq(), {CONTENT_BUCKET:bucket});
  assert.equal(loaded.headers.get("X-ReaderPod-Cache"),"HIT");
  assert.deepEqual(makeTable(await loaded.json()).media_meta,table.media_meta);
  const legacy = storage.get(cacheKey);
  for (const item of [...legacy.blocks,...legacy.sidecar.blocks]) {
    if (item.block_type==="table" && item.media_meta) delete item.media_meta.cell_links_v1;
  }
  const oldHit = await handleWebExtract(makeReq(), {CONTENT_BUCKET:bucket});
  assert.equal(oldHit.headers.get("X-ReaderPod-Cache"),"HIT");
  const oldWire = await oldHit.json();
  assert.equal(makeTable(oldWire).media_meta.cell_links_v1,undefined);
  assert.deepEqual(makeTable(project(oldWire.markdown_body,oldWire.sidecar)).media_meta,table.media_meta);
  assert.equal(origin.mock.callCount(),1);
});

test("HTML table display text resembling Markdown is not an anchor", () => {
  const label = "[visible](https://destination.example/actual?edition=2) | 结尾";
  const input = '<article>'+paragraph+'<table><thead><tr><th>名称</th><th>Reference</th></tr></thead>'
    + '<tbody><tr><td>文本🙂</td><td>'+label+'</td></tr></tbody></table>'+paragraph+'</article>';
  const table = makeTable(htmlToCanonicalMarkdown(input, base));
  assert.deepEqual(table.media_meta.rows,[["文本🙂",label]]);
  assert.equal(table.media_meta.cell_links_v1, undefined);
});

test("large comparison tables retain all cell links without a 128-link cap", () => {
  const rows = Array.from(
    { length: 140 },
    (_, i) => `| Row ${i} | [Spec ${i}](https://destination.example/row/${i}) |`
  ).join("\n");
  const md = `| Name | Link |\n| --- | --- |\n${rows}`;
  const table = makeTable(project(md));
  assert.equal(table.media_meta.cell_links_v1.length, 140);
  assert.equal(table.media_meta.cell_links_v1[139].links[0].href, "https://destination.example/row/139");
});

test("POST /v1/extract preserves prose links, table cell links, inline/side-by-side images, non-AVIF <picture> sources, and editorial alt text", async (t) => {
  const articleUrl = "https://blog.publisher.example/posts/rich-media-and-tables";
  const html = `<!doctype html><html><head><title>Rich Media &amp; Tables</title></head><body><article>
    <p>Introductory editorial paragraph with <a href="https://en.wikipedia.org/wiki/Markdown_(markup_language)">Wikipedia Markdown</a> and sufficient prose to pass extraction thresholds cleanly.</p>
    <table>
      <tr><th><a href="https://destination.example/h">Header Link</a></th><th>Metric</th></tr>
      <tr><td><p>Cell with <a href="/docs/spec">relative link</a></p></td><td>42</td></tr>
    </table>
    <p>Inline sample: <img src="https://cdn.publisher.example/pixel9.jpg" alt="Google Pixel 9 camera sample"> and <a href="https://destination.example/after-img">trailing link</a>.</p>
    <p><img src="https://cdn.publisher.example/left.jpg" alt="Left view"><img src="https://cdn.publisher.example/right.jpg" alt="Right view"></p>
    <picture>
      <source type="image/avif" srcset="/img/chart-1600.avif 1600w">
      <source type="image/jpeg" srcset="/img/chart-1600.jpg 1600w">
      <img src="/img/chart-fallback.jpg" alt="Quarterly chart">
    </picture>
    <p>Closing editorial prose paragraph explaining why structured links, tables, and accessible publisher photography must survive extraction.</p>
  </article></body></html>`;

  t.mock.method(globalThis, "fetch", () =>
    Promise.resolve(new Response(html, { status: 200, headers: { "Content-Type": "text/html; charset=utf-8" } }))
  );

  const resp = await handleWebExtract(
    new Request("https://worker.example/v1/extract", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ url: articleUrl }),
    }),
    {}
  );
  assert.equal(resp.status, 200);
  const wire = await resp.json();
  assert.equal(wire.access_state, "public_full");
  assert.equal(wire.content_format, "markdown_v1");

  // 1. Prose links preserved (including balanced parentheses Wikipedia URL and link after inline image)
  const allProseLinks = wire.blocks.flatMap((b) => (b.rich_spans || []).filter((s) => s.kind === "link"));
  assert.ok(allProseLinks.some((s) => s.href === "https://en.wikipedia.org/wiki/Markdown_(markup_language)"));
  assert.ok(allProseLinks.some((s) => s.href === "https://destination.example/after-img"));

  // 2. Table and header/body cell links preserved (including resolved relative href)
  const table = makeTable(wire);
  assert.deepEqual(table.media_meta.headers, ["Header Link", "Metric"]);
  assert.deepEqual(table.media_meta.rows, [["Cell with relative link", "42"]]);
  assert.deepEqual(table.media_meta.cell_links_v1, [
    { row: 0, column: 0, links: [{ id: "r0c0a0", start: 0, end: 11, href: "https://destination.example/h" }] },
    { row: 1, column: 0, links: [{ id: "r1c0a0", start: 10, end: 23, href: "https://blog.publisher.example/docs/spec" }] },
  ]);

  // 3. All 4 publisher images retained: editorial "Pixel" alt, side-by-side images, and JPEG preferred over AVIF
  const imageBlocks = wire.blocks.filter((b) => b.block_type === "image" || b.block_type === "cover");
  const refs = imageBlocks.map((b) => b.media_ref);
  assert.deepEqual(refs, [
    "https://cdn.publisher.example/pixel9.jpg",
    "https://cdn.publisher.example/left.jpg",
    "https://cdn.publisher.example/right.jpg",
    "https://blog.publisher.example/img/chart-1600.jpg",
  ]);
  assert.equal(imageBlocks[0].plain_text, "Google Pixel 9 camera sample");
  assert.equal(wire.quality_signals.raw_img_count, 4);
  assert.equal(wire.quality_signals.extracted_image_count, 4);
  assert.equal(wire.quality_signals.image_retention_ratio, 1);
});

test("links remain clickable after markdown_v1 translation including Defuddle-escaped parens, duplicate URLs, and table links", async (t) => {
  // AST link integrity checks
  assert.equal(
    verifyMarkdownMarkerIntegrity(
      "See [Markdown](https://en.wikipedia.org/wiki/Markdown_\\(markup_language\\)) for details.",
      "查看 [Markdown](https://en.wikipedia.org/wiki/Markdown_(markup_language)) 了解详情。"
    ).ok,
    true
  );
  assert.equal(
    verifyMarkdownMarkerIntegrity(
      "Read [first](https://destination.example/a) and [second](https://destination.example/a).",
      "阅读 [第一](https://destination.example/a) 和 第二。"
    ).ok,
    false
  );
  assert.equal(
    verifyMarkdownMarkerIntegrity(
      "Read [The [2026] Guide](https://destination.example/guide) today.",
      "阅读 [《[2026] 指南》](https://evil.example/phish)。"
    ).ok,
    false
  );
  assert.equal(
    verifyMarkdownMarkerIntegrity(
      "See [Wiki](https://en.wikipedia.org/wiki/A_(b)_c) here.",
      "查看 [维基](https://en.wikipedia.org/wiki/A_(b)_WRONG) 这里。"
    ).ok,
    false
  );
  assert.equal(
    verifyMarkdownMarkerIntegrity(
      "| Col | Ref |\n| --- | --- |\n| Spec | [Docs](https://destination.example/docs) |",
      "| 列 | 引用 |\n| --- | --- |\n| 规范 | [文档](https://destination.example/docs) |"
    ).ok,
    true
  );

  // End-to-end handleLiveBlockTranslation preserves clickable links after translation
  const srcBlock = "Explore [Markdown](https://en.wikipedia.org/wiki/Markdown_\\(markup_language\\)) and [Spec](https://destination.example/spec).";
  t.mock.method(globalThis, "fetch", () =>
    Promise.resolve(
      Response.json({
        id: "chatcmpl-links-297",
        object: "chat.completion",
        created: Math.floor(Date.now() / 1000),
        model: "google-vertex-ai/google/gemini-3.8-flash",
        choices: [
          {
            index: 0,
            message: {
              role: "assistant",
              content: JSON.stringify({
                elements: [
                  {
                    locator_id: "blk_v1_0000_linktest",
                    translated_text:
                      "探索 [Markdown](https://en.wikipedia.org/wiki/Markdown_(markup_language)) 与 [规范](https://destination.example/spec)。",
                  },
                ],
              }),
            },
            finish_reason: "stop",
          },
        ],
        usage: { prompt_tokens: 40, completion_tokens: 24, total_tokens: 64 },
      })
    )
  );

  const resp = await handleLiveBlockTranslation(
    new Request("https://worker.example/v1/translations/blocks", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({
        target_lang: "zh-Hans",
        content_format: "markdown_v1",
        blocks: [{ locator_id: "blk_v1_0000_linktest", text: srcBlock }],
      }),
    }),
    { CF_AIG_TOKEN: "test-token" }
  );
  assert.equal(resp.status, 200);
  const data = await resp.json();
  assert.equal(data.blocks.length, 1);
  const reparsed = parseMarkdownToCanonicalDocument(data.blocks[0].translated_text);
  const translatedLinks = reparsed.blocks[0].rich_spans.filter((s) => s.kind === "link");
  assert.deepEqual(
    translatedLinks.map((s) => s.href),
    [
      "https://en.wikipedia.org/wiki/Markdown_(markup_language)",
      "https://destination.example/spec",
    ]
  );
});

test("origin HTTP 403 is classified distinctly without bypass or double-fetch, and raw plaintext is never labeled a rich parse", async (t) => {
  // 1. Origin HTTP 403 -> one fetch, precise upstream diagnostics, and terminal unavailable content.
  const blockedOrigin = t.mock.method(globalThis, "fetch", () =>
    Promise.resolve(
      new Response("<html><head><title>403 Forbidden</title></head><body>Access denied</body></html>", {
        status: 403,
        headers: { "Content-Type": "text/html" },
      })
    )
  );
  const resp403 = await handleWebExtract(
    new Request("https://worker.example/v1/extract", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ url: "https://waf-blocked.publisher.example/story" }),
    }),
    { FIRECRAWL_API_KEY: "synthetic", ALLOW_PAID_EXTRACTION_FALLBACK: "true" }
  );
  assert.equal(resp403.status, 200, "a known origin denial is a terminal Reader result");
  assert.equal(blockedOrigin.mock.callCount(), 1, "403 must not refetch the origin or invoke a paid provider");
  const err403 = await resp403.json();
  assert.equal(err403.code, "UPSTREAM_HTTP_ERROR");
  assert.equal(err403.status, 403);
  assert.equal(err403.upstream_status, 403);
  assert.equal(err403.error_category, "http_403");
  assert.equal(err403.access_state, "fetch_failed");
  assert.equal(err403.fallback_reason, "publisher_restricted");
  assert.equal(err403.paywall_policy, "open_web");
  assert.deepEqual(err403.blocks, []);
  assert.equal(err403.markdown_body, undefined);

  // 2. Origin text/plain -> HTTP 422 UNSUPPORTED_CONTENT_TYPE (never 502 parser crash or rich parse)
  t.mock.method(globalThis, "fetch", () =>
    Promise.resolve(
      new Response("Raw plaintext note line 1.\n\nNo HTML markup here.".repeat(10), {
        status: 200,
        headers: { "Content-Type": "text/plain; charset=utf-8" },
      })
    )
  );
  const respPlain = await handleWebExtract(
    new Request("https://worker.example/v1/extract", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ url: "https://notes.publisher.example/plain.txt" }),
    }),
    {}
  );
  assert.equal(respPlain.status, 422);
  const errPlain = await respPlain.json();
  assert.equal(errPlain.code, "UNSUPPORTED_CONTENT_TYPE");
  assert.equal(errPlain.error_category, "unsupported_content_type");
  assert.equal(errPlain.access_state, "unsupported_format");

  // 3. Tagless raw plaintext passed directly to extractArticleFromHtml -> fetch_failed, never public_full
  const tagless = await extractArticleFromHtml(
    "This is raw plaintext without any HTML markup tags at all.",
    "https://notes.publisher.example/mislabeled"
  );
  assert.equal(tagless.access_state, "fetch_failed");
  assert.equal(tagless.fallback_reason, "raw_plaintext_not_html");
  assert.deepEqual(tagless.blocks, []);
  assert.equal(tagless.markdown_body, undefined);
});
