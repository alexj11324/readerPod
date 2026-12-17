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

test("native optional suffix is undefined, not an actual suffix request", async () => {
  const range = { offset: 0, length: body.byteLength, suffix: undefined };
  assert.deepEqual(await load(fake(DISCOVER_CATALOG_R2_KEY, range)), snapshot);
  for (const suffix of [0, 1, body.byteLength, null, false, "", {}, []]) {
    await assert.rejects(load(fake(DISCOVER_CATALOG_R2_KEY, {...range, suffix})), /invalid_catalog_object/);
  }
  for (const metadata of [{ offset:1 }, { length:body.byteLength - 1 }, { offset:undefined }, { length:undefined }]) {
    await assert.rejects(load(fake(DISCOVER_CATALOG_R2_KEY, {...range, ...metadata})), /invalid_catalog_object/);
  }
  await assert.rejects(load(fake("other", range)), /invalid_catalog_object/);
  await assert.rejects(load(fake(DISCOVER_CATALOG_R2_KEY, range, body.slice(0,-1))), /invalid_catalog_object/);
});

test("watchdog failure log is one bounded stage and code; never retry or echo upstream data", async t => {
  const worker = (await import("../index.ts")).default;
  const sensitive = Object.assign(new Error("private content should never appear"), {name:"private name", cause:"private cause"});
  const log = t.mock.method(console, "error", () => {});
  const unexpectedFetch = t.mock.method(globalThis, "fetch", async () => {
    throw new Error("The repair/watchdog fixture must not contact a publisher or canary");
  });
  const range = { offset:0, length:body.byteLength, suffix:undefined };
  for (const [fail, phase, code] of [
    ["completion", "completion", "unavailable"],
    ["released", "completion", "unavailable"],
    ["marker", "marker", "unavailable"],
    ["key", "catalog", "catalog_key"],
    ["partial", "catalog", "catalog_range"],
    ["short", "catalog", "catalog_bytes"],
    ["bad-json", "catalog", "invalid_format"],
    ["enqueue", "enqueue", "unavailable"],
  ]) {
    let sends = 0;
    const before = log.mock.calls.length;
    const env = {
      DISCOVER_AUTOMATIC_READING:"true", DISCOVER_PUBLIC_READING:"true",
      CONTENT_BUCKET:{ async get(key) {
        if (key.endsWith("/complete.json")) {
          if (fail === "completion") throw sensitive;
          return null;
        }
        if (key === "discover/acquisition/v1/"+day+"/released.json") {
          if (fail === "released") throw sensitive;
          return null;
        }
        if (key.startsWith("discover/daily-run/")) {
          if (fail === "marker") throw sensitive;
          return {};
        }
        assert.equal(key, DISCOVER_CATALOG_R2_KEY);
        if (fail === "key") return fake("private key", range);
        if (fail === "partial") return fake(key, {...range, offset:1});
        if (fail === "short") return fake(key, range, body.slice(0,-2));
        if (fail === "bad-json") return fake(key, range, new Uint8Array(body.length));
        return fake(key, range);
      }},
      RSS_QUEUE:{ async send() {} },
      IMPORT_QUEUE:{ async send(job) {
        ++sends;
        assert.deepEqual(job, {kind:"discover_cycle", day});
        throw sensitive;
      }},
    };
    // The same repair tick runs at :15, without also exercising the unrelated
    // half-hour publisher/author synthetic canary in this R2 failure fixture.
    await worker.scheduled({ scheduledTime:Date.parse(day+"T05:15:00Z"), cron:"*/15 * * * *" }, env, {});
    assert.equal(sends, fail === "enqueue" ? 1 : 0);
    assert.equal(log.mock.calls.length, before + 1);
    assert.deepEqual(log.mock.calls[before].arguments, ["discover_cycle_failed", phase, code]);
  }
  assert.equal(unexpectedFetch.mock.callCount(), 0);
});
