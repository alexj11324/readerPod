import test from "node:test";
import assert from "node:assert/strict";
import { readDailyCatalog } from "../reading-catalog.ts";
import { DISCOVER_CATALOG_R2_KEY } from "../discover-metadata.ts";
const now=new Date(), day=now.toISOString().slice(0,10);
const snapshot={daily_run_date:day,run_completed_at:now.toISOString(),items:[{title:"full ☀ test"}]};
const body=new TextEncoder().encode(JSON.stringify(snapshot));
function fake(key=DISCOVER_CATALOG_R2_KEY,range={offset:0,length:body.byteLength},b=body) {
  return {key,range,size:body.byteLength,version:"stable",etag:"c".repeat(32),httpEtag:'"'+"c".repeat(32)+'"',arrayBuffer:async()=>b.buffer,json:async()=>snapshot};
}
const load=(file)=>readDailyCatalog({CONTENT_BUCKET:{get:async(...args)=>{assert.deepEqual(args,[DISCOVER_CATALOG_R2_KEY]);return file;}}},day);
test("full range metadata from R2 GET describes the whole object, including multibyte JSON",async()=>assert.deepEqual(await load(fake()),snapshot));
test("partial offsets, incomplete bytes, wildcard shape and wrong object never pass",async()=>{
  for(const f of [fake(DISCOVER_CATALOG_R2_KEY,{offset:4,length:body.byteLength}),fake(DISCOVER_CATALOG_R2_KEY,{offset:0,length:body.byteLength-1}),fake(DISCOVER_CATALOG_R2_KEY,{offset:0,length:body.byteLength},body.slice(0,-2)),fake(DISCOVER_CATALOG_R2_KEY,{suffix:body.byteLength}),fake("wrong-object"),fake(""),fake(DISCOVER_CATALOG_R2_KEY,{offset:0,length:body.byteLength,suffix:1}),fake(DISCOVER_CATALOG_R2_KEY,"invalid")]){
    await assert.rejects(load(f),/invalid_catalog_object/);
  }
});
test("omitted range remains supported and current day checks remain intact",async()=>{
  assert.deepEqual(await load({...fake(),range:undefined}),snapshot);
  await assert.rejects(load({...fake(),range:undefined,json:async()=>({...snapshot,daily_run_date:"2000-01-01"})}),/reading_catalog_not_current/);
});
