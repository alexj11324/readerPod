import assert from "node:assert/strict";
import { timingSafeEqual } from "node:crypto";
import { test } from "node:test";
import { privateReleaseProbe } from "../release-readiness.ts";

test("protected readiness only accepts a current, matching peer", async () => {
  const previous = crypto.subtle.timingSafeEqual;
  Object.defineProperty(crypto.subtle, "timingSafeEqual", {
    configurable: true,
    value: (a, b) => timingSafeEqual(Buffer.from(a), Buffer.from(b)),
  });
  try {
    const secret = "a".repeat(64), artifact = "b".repeat(64), nonce = "c".repeat(32);
    const env = { RELEASE_VERIFY_HOST: "ops.example.test", RELEASE_VERIFY_SECRET: secret,
      RELEASE_VERSION: { id: "00000000-0000-0000-0000-000000000001" },
      RELEASE_PAIR_MODE: "artifact-v1", RELEASE_EXPECTED_DJANGO_ARTIFACT: artifact };
    let forwarded = 0;
    const probe = (token, reported) => privateReleaseProbe(
      new Request(`https://ops.example.test/v1/ops/release-ready?nonce=${nonce}`,
        { headers: { "X-ReaderPod-Release-Verify": token, Cookie: "test=irrelevant" } }),
      env, "fixture-only-service-secret", async (request) => {
        forwarded += 1;
        assert.equal(new URL(request.url).pathname, "/v1/internal/release-ready");
        assert.equal(request.headers.get("cookie"), null);
        return Response.json({ nonce, djangoSource: "d".repeat(40),
          migrationLeafDigest: "sha256:" + "e".repeat(64), pendingMigrations: 0,
          dbVendor: "postgresql", djangoArtifact: reported },
          { headers: { "cache-control": "private, no-store" } });
      });
    assert.equal((await probe("f".repeat(64), artifact)).status, 404);
    assert.equal(forwarded, 0);
    assert.equal((await probe(secret, "0".repeat(64))).status, 503);
    const ready = await probe(secret, artifact);
    assert.equal(ready.status, 200);
    assert.equal(ready.headers.get("cache-control"), "private, no-store");
    assert.equal((await ready.json()).djangoArtifact, artifact);
  } finally {
    if (previous === undefined) delete crypto.subtle.timingSafeEqual;
    else Object.defineProperty(crypto.subtle, "timingSafeEqual", { configurable: true, value: previous });
  }
});
