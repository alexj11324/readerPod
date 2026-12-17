// Shared by the local harness and the comparator for cost attribution only.
// Registry identity and the independent baseline inventory use their own keys.
export function enrichmentTimingKey(domain, authorName, handle) {
  return domain.toLowerCase().replace(/^www\./, "") + "::" + (handle || authorName).toLowerCase();
}

export const MAX_QUEUE_RETRIES = 5; // wrangler.jsonc consumers

export function queuedMessage(body, delaySeconds = 0, scale = 1) {
  const queuedAt = Date.now();
  return {
    body,
    id: "local-" + crypto.randomUUID(),
    attempts: 1,
    queuedAt,
    visibleAt: queuedAt + delaySeconds * 1000 * scale,
    delaySeconds,
  };
}

// Record batch arrival separately from per-message execution. A queued delivery
// may wait behind other authors in the same batch or be retried before admission.
export function beginDelivery(item, batchId, deliveredAt) {
  const { body } = item;
  const event = {
    message_id: item.id,
    batch_id: batchId,
    kind: body.kind,
    trigger: body.trigger || body.kind,
    seed_key: body.kind === "author_enrich" ? enrichmentTimingKey(body.domain, body.authorName, body.handle) : null,
    checkpoint: body.continuationCheckpoint ?? null,
    attempt: item.attempts,
    enqueued_ms: item.queuedAt,
    requested_delay_s: item.delaySeconds,
    visible_ms: item.visibleAt,
    delivered_ms: deliveredAt,
    disposition: null,
    decision_ms: null,
    retry_delay_s: null,
    next_visible_ms: null,
  };
  function decide(disposition, delay = null) {
    if (event.disposition) return;
    event.disposition = disposition;
    event.decision_ms = Date.now();
    event.retry_delay_s = delay;
  }
  const message = {
    body,
    attempts: item.attempts,
    id: item.id,
    timestamp: new Date(item.queuedAt),
    ack() { decide("ack"); },
    retry(options) { decide("retry", options?.delaySeconds ?? 0); },
  };
  function finish(batchFailed) {
    // An explicit ack survives a later batch exception. Only unacknowledged
    // deliveries need implicit transport redelivery.
    if (!event.disposition) {
      if (batchFailed) decide("batch_retry", 0);
      else decide("implicit_ack");
    }
    event.batch_finished_ms = Date.now();
    if (event.retry_delay_s == null) return null;
    if (item.attempts > MAX_QUEUE_RETRIES) {
      event.disposition = "dead_letter";
      return null;
    }
    // Preserve original publication time and ID across attempts. Retry backoff
    // is never subject to the optional revalidation compression factor.
    event.next_visible_ms = event.batch_finished_ms + event.retry_delay_s * 1000;
    return { ...item, attempts: item.attempts + 1, visibleAt: event.next_visible_ms };
  }
  return { message, event, finish };
}
