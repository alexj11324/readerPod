import assert from "node:assert/strict";
import { test } from "node:test";
import { privateReleaseProbe } from "../release-readiness.ts";

test("protected artifact readiness requires a matching, expiring Ed25519 ticket", async () => {
  const pair = await crypto.subtle.generateKey("Ed25519", true, ["sign", "verify"]);
  const hex = bytes => Buffer.from(bytes).toString("hex");
  const key = hex(await crypto.subtle.exportKey("raw", pair.publicKey));
  const artifact = "b".repeat(64), nonce = "c".repeat(32), source = "d".repeat(40);
  const route = "/v1/ops/release-ready", host = "ops.example.test", phase = "W0-D";
  const version = "00000000-0000-0000-0000-000000000001";
  const issued = Math.floor(Date.now() / 1000);
  const env = { RELEASE_VERIFY_HOST: host, RELEASE_VERIFY_PUBLIC_KEY: key,
    RELEASE_VERIFY_EXPIRES_AT: String(issued + 90), RELEASE_VERIFY_PHASE: phase,
    RELEASE_VERIFY_DJANGO_SOURCE: source, RELEASE_VERSION: { id: version },
    RELEASE_PAIR_MODE: "artifact-v1", RELEASE_EXPECTED_DJANGO_ARTIFACT: artifact };
  const ticket = async (n = nonce, expiry = issued + 30) => {
    const body = ["readerpod-release-ticket-v1", "GET", host, route, phase, source, artifact, version, n, issued, expiry].join("\n");
    const signature = hex(await crypto.subtle.sign("Ed25519", pair.privateKey, new TextEncoder().encode(body)));
    return `${issued}.${expiry}.${signature}`;
  };
  let forwarded = 0;
  const probe = (signed, reported = artifact, options = {}, suffix = "") =>
    privateReleaseProbe(new Request(`https://${host}${route}?nonce=${nonce}${suffix}`,
      { headers: { "X-ReaderPod-Release-Ticket": signed, "X-ReaderPod-Release-Verify": "a".repeat(64),
        Cookie: "test=irrelevant" } }), { ...env, ...options }, "fixture-only-service-secret", async request => {
      forwarded += 1;
      assert.equal(new URL(request.url).pathname, "/v1/internal/release-ready");
      assert.equal(request.headers.get("cookie"), null);
      assert.equal(request.headers.get("x-readerpod-release-ticket"), null);
      return Response.json({ nonce, djangoSource: source,
        migrationLeafDigest: "sha256:" + "e".repeat(64), pendingMigrations: 0,
        dbVendor: "postgresql", djangoArtifact: reported },
      { headers: { "cache-control": "private, no-store" } });
    });
  assert.equal((await probe("", artifact, { RELEASE_VERIFY_SECRET: "a".repeat(64) })).status, 404);
  assert.equal((await probe(await ticket("f".repeat(32)))).status, 404);
  assert.equal((await probe(await ticket(), artifact, { RELEASE_VERIFY_EXPIRES_AT: String(issued) })).status, 404);
  assert.equal(forwarded, 0);
  assert.equal((await probe(await ticket(), "0".repeat(64))).status, 503);
  const ready = await probe(await ticket());
  assert.equal(ready.status, 200);
  assert.equal(ready.headers.get("cache-control"), "private, no-store");
  assert.equal((await ready.json()).djangoArtifact, artifact);
});
