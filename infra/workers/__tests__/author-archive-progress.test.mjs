import assert from "node:assert/strict";
import { it } from "node:test";
import { MAX_FETCHED_PAGE_URLS, mergePaginationLedgers } from "../author-registry.ts";
import { archiveContinuationDelay } from "../authors.ts";
import { noteOriginHttpResult } from "../origin-throttle.ts";

it("retires consumed cursors even when the fetched history is full", () => {
  const url = n => "https://sample.org/api/v1/archive?cursor=" + n;
  const full = Array.from({ length: MAX_FETCHED_PAGE_URLS }, (_, i) => url(i));
  const result = mergePaginationLedgers({
    existingFetched: full, incomingFetched: [url(700)],
    existingNext: [url(700)], incomingNext: [url(0), url(701)],
  });
  assert.deepEqual(result.nextArchiveUrls, [url(701)]);
  assert.deepEqual(result.fetchedPageUrls, [...full.slice(1), url(700)]);
});

it("carries the longest pending origin cooldown across queue deliveries", t => {
  t.mock.method(Date, "now", () => 1000);
  const page = "https://sample.org/api/v1/archive?cursor=next";
  noteOriginHttpResult("https://www.sample.org/", 429, "90");
  noteOriginHttpResult("https://other.org/", 503);
  assert.equal(archiveContinuationDelay(["deepwalk://foo", "https://other.org/", page], 1500), 90);
  assert.equal(archiveContinuationDelay([page], 91000), 5);
  assert.equal(archiveContinuationDelay(["https://unrelated.org"]), 5);
});
