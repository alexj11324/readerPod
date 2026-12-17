import test from "node:test";
import assert from "node:assert/strict";

import { noteOriginHttpResult, originCooldownMs, retryAfterMs, withOriginConcurrency } from "../origin-throttle.ts";

test("serializes concurrent operations for the same origin without blocking other origins", async () => {
  const events = [];
  const operation = (name, host, delayMs) => withOriginConcurrency(`https://${host}/feed`, async () => {
    events.push(`${name}:start`);
    await new Promise((resolve) => setTimeout(resolve, delayMs));
    events.push(`${name}:end`);
  });

  await Promise.all([
    operation("first", "example.com", 15),
    operation("second", "example.com", 1),
    operation("other", "other.example", 1),
  ]);

  assert.ok(events.indexOf("other:start") < events.indexOf("first:end"));
  assert.ok(events.indexOf("second:start") > events.indexOf("first:end"));
});


test("does not contact an origin when its circuit opens while a probe is queued", async () => {
  const host = `queued-circuit-${Date.now()}.example`;
  let secondCalled = false;

  const first = withOriginConcurrency(`https://${host}/first`, async () => {
    noteOriginHttpResult(`https://${host}/first`, 429);
  });
  const second = withOriginConcurrency(`https://${host}/second`, async () => {
    secondCalled = true;
  });

  await first;
  await assert.rejects(second, /origin_throttle_open/);
  assert.equal(secondCalled, false);
});

test("scheduled consumers keep rate limit dates beyond the interactive circuit duration", () => {
  const before = Date.now();
  const deadline = new Date(before + 3_600_000).toUTCString();
  const duration = retryAfterMs(deadline);
  assert.ok(duration > 3_590_000 && duration <= 3_600_000);
  assert.equal(retryAfterMs("3600"), 3_600_000);
  assert.equal(retryAfterMs("0"), 0);
  assert.equal(retryAfterMs("invalid"), 120_000);
  assert.equal(retryAfterMs(null), 120_000);
  assert.equal(retryAfterMs("-4"), 120_000);
  const url = "https://interactive.example/article";
  noteOriginHttpResult(url, 429, deadline);
  assert.ok(originCooldownMs(url) <= 300_000 && originCooldownMs(url) > 290_000);
});
