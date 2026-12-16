import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { createReaderPodWorker, setContainerFetchForTests } from "../index.ts";
const observations = [];
const worker = createReaderPodWorker(value => observations.push(value));

const fixture = JSON.parse(readFileSync(0, "utf8"));
const { origin, a, b, a_cap: aCap, b_cap: bCap } = fixture;
const prefix = "/v1/sync/account/erasure-requests/";
assert.ok(/^http:\/\/127\.0\.0\.1:[0-9]+$/.test(origin));
assert.ok([a,b].every(value => /^[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}$/.test(value)));
const allowed = new Set([prefix+a,prefix+b]);
const receipt = "X-ReaderPod-Erasure-Receipt";
const artifact = "d".repeat(64);
const env = { RELEASE_PAIR_MODE:"artifact-v1", RELEASE_EXPECTED_DJANGO_ARTIFACT:artifact,
  WORKER_SHARED_SECRET:"synthetic-sync-fixture" };
let mounts = 0;
setContainerFetchForTests(async request => {
  const url = new URL(request.url);
  assert.ok(url.origin === "https://fixture.invalid" && allowed.has(url.pathname) && !url.search);
  assert.ok(request.method === "GET" && request.redirect === "manual");
  assert.ok(!request.headers.has("Authorization"));
  assert.ok(request.headers.get("X-ReaderPod-Expected-Django-Artifact") === artifact);
  ++mounts;
  return fetch(new URL(url.pathname,origin), {
    headers:new Headers(request.headers), redirect:"manual", signal:AbortSignal.timeout(3500),
  });
});
async function poll(job, headers, status) {
  const response = await worker.fetch(new Request("https://fixture.invalid"+prefix+job,{headers}),
    env,{waitUntil(){}});
  assert.equal(response.status,status);
  assert.equal(response.headers.get("Cache-Control"),"private, no-store");
  assert.ok(!response.headers.has("X-ReaderPod-Django-Artifact"));
  assert.ok(response.headers.get("Vary").toLowerCase().split(",").map(value => value.trim()).includes(receipt.toLowerCase()));
  const body = await response.text();
  assert.ok(!body.includes(aCap) && !body.includes(bCap), "synthetic recovery capability reached a public body");
  assert.ok(![...response.headers.values()].some(value => value.includes(aCap) || value.includes(bCap)),
    "synthetic recovery capability reached a public header");
  return JSON.parse(body);
}
try {
  const missing = await poll(a,{},404);
  await poll(a,{[receipt]:"bad"},404);
  // The sole dedicated canonical path never normalizes alternate spellings
  // into a recovery command, nor accepts parallel underscore headers.
  await poll(a,{[receipt]:aCap, "X-ReaderPod_Erasure_Receipt":aCap},404);
  await poll(a+"/",{[receipt]:aCap},404);
  await poll(a+"?extra=fixture",{[receipt]:aCap},404);
  await poll("%"+a.charCodeAt(0).toString(16)+a.slice(1),{[receipt]:aCap},404);
  assert.equal(mounts,0);
  const pending = await poll(a,{[receipt]:aCap},200);
  assert.deepEqual(pending,{policy:"readerpod-erasure-v1",job_id:a,status:"pending",apple_revocation:"pending"});
  assert.deepEqual(await poll(a,{[receipt]:aCap},200),pending);
  assert.deepEqual(await poll(b,{[receipt]:aCap},404),missing);
  assert.deepEqual(await poll(a,{[receipt]:bCap},404),missing);
  const held = await poll(b,{[receipt]:bCap},503);
  assert.equal(held.error_code,"account_erasure_unavailable");
  assert.deepEqual(Object.keys(held).sort(),["error_code","message"]);
  assert.equal(mounts,5);
  console.log("ok active pending replay, owner-isolated misses and historical terminal hold; 5 mounts");
  // A defective *matched* backend puts the synthetic capability into its
  // response. The edge must reject the entire body without logging or echoing.
  setContainerFetchForTests(async request => {
    assert.ok(request.headers.get(receipt) === aCap);
    return Response.json({...pending,receipt_token:aCap},{
      headers:{"Cache-Control":"private, no-store","X-ReaderPod-Django-Artifact":artifact},
    });
  });
  assert.deepEqual(await poll(a,{[receipt]:aCap},503),held);
  for (const status of [401,403]) {
    // A correctly paired artifact may still refuse. A valid-looking
    // body may not turn that refusal into pending, even after a prior hit.
    setContainerFetchForTests(async () => Response.json(pending,{
      status,headers:{"Cache-Control":"private, no-store","X-ReaderPod-Django-Artifact":artifact},
    }));
    assert.deepEqual(await poll(a,{[receipt]:aCap},503),held);
  }
  assert.equal(mounts,5);
  assert.equal(observations.length,0);
  console.log("ok echoed receipt and paired 401/403 refused; zero extra mounts");
} finally {
  setContainerFetchForTests(null);
}
