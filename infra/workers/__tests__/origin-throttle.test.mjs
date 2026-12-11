import test from "node:test";
import assert from "node:assert/strict";

import { withOriginConcurrency } from "../origin-throttle.ts";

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
