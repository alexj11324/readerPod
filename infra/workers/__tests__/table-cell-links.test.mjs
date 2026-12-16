import assert from 'node:assert/strict';
import test from 'node:test';
import {handleWebExtract} from "../extract.ts";
import {parseMarkdownToCanonicalDocument,htmlToCanonicalMarkdown,convertLegacyBlocksToMarkdown} from '../markdown-content.ts';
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
