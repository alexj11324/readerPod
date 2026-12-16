import { verifiedLinkedProductFixture } from "./fixtures/verified-product.mjs";
import assert from "node:assert/strict";
import { writeFileSync } from "node:fs";
import { test } from "node:test";
import worker, { setClerkJwtVerifierForTests } from "../index.ts";
import { parseMarkdownToCanonicalDocument, sha256HexSync } from "../markdown-content.ts";

test("paired stable SSE changes equal table labels by leaf without sending or swapping original URLs", async () => {
  const destinations = ["https://first.invalid/install?edition=27#page-4", "https://second.invalid/punctuation?view=mobile#table-11"];
  const source = `| Installation | Formatting |\n| --- | --- |\n| See 🙂 [Reference](${destinations[0]}) | Other: [Reference](${destinations[1]}) |\n`;
  const document = parseMarkdownToCanonicalDocument(source, null);
  const table = document.blocks.find(b => b.block_type === "table");
  const revision = sha256HexSync(source);
  const leaves = table.media_meta.cell_links_v1.flatMap(c => c.links.map(a => ({
    locator_id: "unit1_" + sha256HexSync(JSON.stringify([revision,table.locator_id,a.id])),
    text: table.media_meta.rows[c.row-1][c.column].slice(a.start,a.end),
    href: a.href,
  })));
  assert.deepEqual(leaves.map(x=>x.text),["Reference","Reference"]);
  const fakeCache = new Map();
  const bucket = {
    get: async key => fakeCache.has(key) ? { json: async () => JSON.parse(fakeCache.get(key)) } : null,
    put: async (key,value) => fakeCache.set(key,value),
    delete: async key => fakeCache.delete(key),
  };
  const env={CF_AIG_TOKEN:"offline-token",EDGE_REQUIRE_AUTH:"false",CONTENT_BUCKET:bucket};
  const oldFetch=globalThis.fetch;
  let calls=0;
  const labels=["安装指南","标点与格式说明"];
  const signed=owner=>verifiedLinkedProductFixture(worker,setClerkJwtVerifierForTests,{actor:owner,token:owner});
  globalThis.fetch=async (_input,init) => {
    calls++;
    const wire=String(init?.body);
    assert.ok(!destinations.some(url=>wire.includes(url)));
    assert.ok(!wire.includes(revision));
    const items=leaves.map((leaf,i)=>({locator_id:leaf.locator_id,translated_text:calls===1 ? labels[i] : ["新版安装指南","新版标点说明"][i]})).reverse();
    const frame=(delta,finish_reason)=>`data: ${JSON.stringify({id:"synthetic",object:"chat.completion.chunk",created:0,
      model:"fixture",choices:[{index:0,delta,finish_reason}]})}\n\n`;
    return new Response(frame({content:JSON.stringify({elements:items})},null)+frame({},"stop")+"data: [DONE]\n\n",
      {headers:{"Content-Type":"text/event-stream"}});
  };
  try {
    const capabilities=await signed("fixture-owner-token")(new Request("https://fixture.invalid/v1/translations/blocks/capabilities",{headers:{Authorization:"Bearer fixture-owner-token"}}),env,{});
    const cap = {status:capabilities.status,headers:Object.fromEntries(capabilities.headers),body:await capabilities.json()};
    assert.equal(cap.body.locator_contract,"stable_leaf_v1");
    const translate=async owner=>{
      const request=new Request("https://fixture.invalid/v1/translations/blocks/stable/stream",{
        method:"POST",headers:{Authorization:`Bearer ${owner}`},
        body:JSON.stringify({locator_contract:"stable_leaf_v1",locator_revision:revision,target_lang:"zh-Hans",
          blocks:leaves.map(({locator_id,text})=>({locator_id,text}))}),
      });
      const response=await signed(owner)(request,env,{});
      assert.equal(response.status,200);
      const wire=await response.text();
      const rows=wire.split(/\r?\n\r?\n/).filter(s=>s.startsWith("data:")).map(s=>JSON.parse(s.slice(5)));
      assert.ok(rows.every(r=>r.locator_revision===revision));
      const done=rows.at(-1);
      assert.deepEqual([done.type,done.validated_count,done.unresolved_locator_ids],["done",2,[]]);
      const blocks=rows.filter(r=>r.type==="block");
      const translated=new Map(blocks.map(r=>[r.locator_id,r.translated_text]));
      return { blocks, wire, links:leaves.map(leaf=>({text:translated.get(leaf.locator_id),href:leaf.href})) };
    };
    const a=await translate("synthetic-owner-a");
    assert.deepEqual(a.blocks.map(r=>r.locator_id),leaves.map(l=>l.locator_id).reverse());
    assert.deepEqual(a.links,labels.map((text,i)=>({text,href:destinations[i]})));
    assert.deepEqual((await translate("synthetic-owner-a")).links,a.links);
    assert.equal(calls,1);
    assert.deepEqual((await translate("synthetic-owner-b")).links,["新版安装指南","新版标点说明"].map((text,i)=>({text,href:destinations[i]})));
    assert.equal(calls,2);
    const jsonRequest=new Request("https://fixture.invalid/v1/translations/blocks/stable",{
      method:"POST",headers:{Authorization:"Bearer synthetic-owner-a"},
      body:JSON.stringify({locator_contract:"stable_leaf_v1",locator_revision:revision,target_lang:"zh-Hans",
        blocks:leaves.map(({locator_id,text})=>({locator_id,text}))}),
    });
    const jsonResponse=await signed("synthetic-owner-a")(jsonRequest,env,{});
    const jsonWire=await jsonResponse.text();
    assert.equal(jsonResponse.status,200);
    assert.deepEqual(JSON.parse(jsonWire).blocks.map(b=>b.translated_text),labels);
    assert.equal(calls,2);
    if (process.env.COPIN_VECTOR_JSON) {
      writeFileSync(process.env.COPIN_VECTOR_JSON,JSON.stringify({
        capability:cap, revision, leaves:leaves.map(({locator_id,text})=>({locator_id,text})),
        sse:a.wire, json:jsonWire,
      }));
    }
  } finally {
    setClerkJwtVerifierForTests(null);
    globalThis.fetch=oldFetch;
  }
});
