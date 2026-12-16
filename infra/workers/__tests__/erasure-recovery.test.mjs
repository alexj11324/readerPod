import assert from "node:assert/strict";
import test from "node:test";
import worker, { buildContainerForwardRequest, setClerkJwtVerifierForTests, setContainerFetchForTests } from "../index.ts";

const receipt = "X-ReaderPod-Erasure-Receipt";
const root = "/v1/sync/account/erasure-requests";
const job = "11111111-2222-3333-4444-555555555555";
const token = "Z".repeat(43);
const origin = "https://fixture.invalid";
const artifact = "d".repeat(64);
const env = { RELEASE_PAIR_MODE: "artifact-v1", RELEASE_EXPECTED_DJANGO_ARTIFACT: artifact,
  WORKER_SHARED_SECRET: "synthetic-sync-fixture" };
const pending = { policy: "readerpod-erasure-v1", job_id: job, status: "pending", apple_revocation: "pending" };
const headers = { "Cache-Control": "private, no-store", "X-ReaderPod-Django-Artifact": artifact };

test("only matched and bounded pending responses cross the recovery boundary", async t => {
  t.after(() => setContainerFetchForTests(null));
  let calls = 0;
  let reply = () => Response.json(pending, { headers });
  setContainerFetchForTests(async request => {
    calls++;
    assert.equal(request.headers.get(receipt), token);
    assert.ok(!request.headers.has("Authorization") && !request.headers.has("X-ReaderPod-Api-User-Id"));
    assert.equal(request.headers.get("X-ReaderPod-Expected-Django-Artifact"), artifact);
    return reply();
  });
  const request = () => new Request(origin + root + "/" + job, { headers: {
    [receipt]: token, Authorization: "Bearer do-not-forward", "X-ReaderPod-Api-User-Id": "ignore-me",
  } });
  const ask = () => worker.fetch(request(), env, { waitUntil() {} });
  const positive = await ask();
  assert.equal(positive.status, 200);
  assert.deepEqual(await positive.json(), pending);
  assert.equal(positive.headers.get("Vary"), "X-ReaderPod-Erasure-Receipt, Authorization");
  for (const defect of [
    () => Response.json({ ...pending, receipt_token: token }, { headers }),
    () => Response.json({ ...pending, status: "completed", apple_revocation: "revoked" }, { headers }),
    () => Response.json(pending, { headers, status: 401 }),
    () => Response.json(pending, { headers, status: 403 }),
    () => Response.json(pending, { headers: { ...headers, "X-ReaderPod-Django-Artifact": "c".repeat(64) } }),
    () => Response.json(pending, { headers: { ...headers, "Cache-Control": "public, no-store" } }),
    () => new Response(JSON.stringify(pending) + " ".repeat(513), { headers }),
  ]) {
    reply = defect;
    const rejected = await ask();
    assert.equal(rejected.status, 503);
    assert.ok(!(await rejected.text()).includes(token));
  }
  assert.equal(calls, 8);
  const noPair = await worker.fetch(request(), {}, { waitUntil() {} });
  assert.equal(noPair.status, 503);
  assert.equal(calls, 8);
});

test("admission hold never reaches Django or treats other credentials as Clerk bearer", async t => {
  t.after(() => {
    setContainerFetchForTests(null);
    setClerkJwtVerifierForTests(null);
  });
  setClerkJwtVerifierForTests(async value => value === "synthetic-only" ? { ok: true, sub: "user_fixture" }
    : { ok: false, reason: "invalid" });
  setContainerFetchForTests(async () => assert.fail("uncommissioned erasure must not reach Django"));
  const ask = headers => worker.fetch(new Request(origin + root, { method: "POST", headers }), env, { waitUntil() {} });
  for (const headers of [{}, { Authorization: "Bearer arbitrary" }, { "X-Worker-Secret": env.WORKER_SHARED_SECRET }]) {
    assert.equal((await ask(headers)).status, 401);
  }
  const hold = await ask({ Authorization: "Bearer synthetic-only" });
  assert.equal(hold.status, 503);
  assert.equal(hold.headers.get("Vary"), "Authorization");
  assert.equal((await hold.json()).error_code, "account_erasure_unavailable");
  const alternate = new Request(origin + "/v1/library/items", { headers: {
    [receipt]: token, "X-ReaderPod_Erasure_Receipt": token,
  } });
  const forwarded = buildContainerForwardRequest(alternate);
  assert.ok(!forwarded.headers.has(receipt) && !forwarded.headers.has("X-ReaderPod_Erasure_Receipt"));
});
