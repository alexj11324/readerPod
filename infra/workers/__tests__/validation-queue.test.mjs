import { test } from "node:test";
import assert from "node:assert/strict";
import { beginDelivery, enrichmentTimingKey, MAX_QUEUE_RETRIES, queuedMessage } from "../../scripts/validation-queue.mjs";

const body = {
  kind: "author_enrich",
  domain: "www.example.org",
  authorName: "Editor Example",
  trigger: "incomplete_revalidate",
};

test("retries retain queue identity, timestamp and uncompressed backoff", () => {
  const item = queuedMessage(body, 1800, 0);
  assert.equal(item.visibleAt, item.queuedAt);
  const first = beginDelivery(item, "batch1", Date.now());
  assert.equal(first.event.seed_key, "example.org::editor example");
  assert.equal(first.event.requested_delay_s, 1800);
  first.message.retry({ delaySeconds: 30 });
  const retry = first.finish(false);
  assert.equal(retry.visibleAt - first.event.batch_finished_ms, 30000);
  assert.equal(first.event.next_visible_ms, retry.visibleAt);
  const second = beginDelivery(retry, "batch2", retry.visibleAt);
  assert.equal(second.message.id, first.message.id);
  assert.equal(second.message.timestamp.getTime(), first.message.timestamp.getTime());
  assert.equal(second.message.attempts, 2);
  assert.equal(second.event.trigger, first.event.trigger);
  assert.notEqual(second.event.batch_id, first.event.batch_id);
  second.message.ack();
  assert.equal(second.finish(true), null, "batch failure must not resurrect an acknowledged message");
  assert.equal(second.event.disposition, "ack");
});

test("transport exceptions and exhausted retries remain auditable", () => {
  let item = queuedMessage(body, 1800);
  const original = item.id;
  assert.equal(item.visibleAt - item.queuedAt, 1_800_000);
  for (let attempt = 1; attempt <= MAX_QUEUE_RETRIES + 1; attempt++) {
    const delivery = beginDelivery(item, "batch" + attempt, item.visibleAt);
    assert.equal(delivery.message.id, original);
    assert.equal(delivery.message.attempts, attempt);
    item = delivery.finish(true);
    assert.equal(delivery.event.disposition, attempt === MAX_QUEUE_RETRIES + 1 ? "dead_letter" : "batch_retry");
  }
  assert.equal(item, null);
});

test("seed timing keys collapse www and preserve handles", () => {
  assert.equal(enrichmentTimingKey("WWW.Example.org", "Editor Example"), "example.org::editor example");
  assert.equal(enrichmentTimingKey("x.com", "Editor Example", "Editor_One"), "x.com::editor_one");
});
