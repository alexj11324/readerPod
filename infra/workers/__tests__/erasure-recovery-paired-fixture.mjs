import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { createReaderPodWorker, setClerkJwtVerifierForTests, setContainerFetchForTests } from "../index.ts";

const f = JSON.parse(readFileSync(0, "utf8"));
const origin = new URL(f.origin);
assert.match(origin.origin, /^http:\/\/127\.0\.0\.1:[0-9]+$/);
const root = "/v1/sync/account/erasure-requests";
const capability = "X-ReaderPod-Erasure-Receipt";
const artifact = "d".repeat(64);
const validPaths = new Set([f.active, f.terminal, f.legacy, f.unfrozen, f.unknown].map(job => root + "/" + job));
const env = { RELEASE_PAIR_MODE: "artifact-v1", RELEASE_EXPECTED_DJANGO_ARTIFACT: artifact,
  WORKER_SHARED_SECRET: "synthetic-sync-fixture" };
const worker = createReaderPodWorker();
let mounted = 0;
setContainerFetchForTests(async request => {
  const url = new URL(request.url);
  assert.equal(url.origin, "https://fixture.invalid");
  assert.ok(validPaths.has(url.pathname) && !url.search);
  assert.equal(request.method, "GET");
  assert.equal(request.redirect, "manual");
  assert.ok(!request.headers.has("Authorization") && !request.headers.has("X-ReaderPod-Api-User-Id"));
  assert.equal(request.headers.get("X-ReaderPod-Expected-Django-Artifact"), artifact);
  mounted++;
  return fetch(new URL(url.pathname, origin), {
    headers: new Headers(request.headers), redirect: "manual", signal: AbortSignal.timeout(3500),
  });
});
setClerkJwtVerifierForTests(async token => (
  token === "synthetic-clerk-owner" ? { ok: true, sub: "user_fixture" } : { ok: false, reason: "invalid" }
));
async function ask(path, init, status) {
  const response = await worker.fetch(new Request("https://fixture.invalid" + path, init), env, { waitUntil() {} });
  assert.equal(response.status, status);
  assert.equal(response.headers.get("Cache-Control"), "private, no-store");
  assert.ok(!response.headers.has("X-ReaderPod-Django-Artifact"));
  const body = await response.text();
  assert.ok(![f.token, f.other].some(token => body.includes(token)));
  return JSON.parse(body);
}
try {
  const path = root + "/" + f.active;
  const header = { [capability]: f.token };
  const missing = await ask(path, {}, 404);
  assert.deepEqual(await ask(path + "?receipt_token=" + f.token, { headers: header }, 404), missing);
  assert.deepEqual(await ask(path + "/", { headers: header }, 404), missing);
  assert.deepEqual(await ask(path, { headers: { ...header, "X-ReaderPod_Erasure_Receipt": f.token } }, 404), missing);
  assert.equal(mounted, 0);

  const waiting = { policy: "readerpod-erasure-v1", job_id: f.active, status: "pending", apple_revocation: "pending" };
  assert.deepEqual(await ask(path, { headers: { ...header, Authorization: "Bearer synthetic-no-forward" } }, 200), waiting);
  assert.deepEqual(await ask(path, { headers: header }, 200), waiting);
  for (const job of [f.legacy, f.unfrozen, f.terminal, f.unknown]) {
    assert.deepEqual(await ask(root + "/" + job, { headers: header }, 404), missing);
  }
  assert.deepEqual(await ask(path, { headers: { [capability]: f.other } }, 404), missing);
  assert.equal(mounted, 7);

  await ask(root, { method: "POST" }, 401);
  const held = await ask(root, { method: "POST", headers: { Authorization: "Bearer synthetic-clerk-owner" } }, 503);
  assert.equal(held.error_code, "account_erasure_unavailable");
  assert.equal(mounted, 7);
  console.log("paired pending status and typed refusal: verified");
} finally {
  setContainerFetchForTests(null);
  setClerkJwtVerifierForTests(null);
}
