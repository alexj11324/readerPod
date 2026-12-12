// Regression: single-owner adapter-ledger consumption contract.
import { test } from "node:test";
import assert from "node:assert/strict";
import { classifyAdapterTokenConsumption } from "../authors.ts";

test("definitive negatives consume terminally; transient failures preserve token", () => {
  // 404/410 dead archive endpoints must drain (no infinite retry)
  assert.equal(classifyAdapterTokenConsumption({ method: "failed", failureStatus: 404 }), "consume_terminal");
  assert.equal(classifyAdapterTokenConsumption({ method: "failed", failureStatus: 410 }), "consume_terminal");
  // transient failures must keep the original token — continuation state is never lost
  assert.equal(classifyAdapterTokenConsumption({ method: "failed", failureStatus: 429 }), "keep");
  assert.equal(classifyAdapterTokenConsumption({ method: "failed", failureStatus: 500 }), "keep");
  assert.equal(classifyAdapterTokenConsumption({ method: "failed", failureStatus: 503 }), "keep");
  assert.equal(classifyAdapterTokenConsumption({ method: "failed" }), "keep");
  assert.equal(classifyAdapterTokenConsumption(null), "keep");
});

test("successful fetches consume exactly once regardless of replacements", () => {
  for (const method of ["wordpress_api", "ghost_api", "substack_archive_api", "html", "feed"]) {
    assert.equal(classifyAdapterTokenConsumption({ method }), "consume");
  }
});
