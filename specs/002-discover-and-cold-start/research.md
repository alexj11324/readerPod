# Discover recovery cost and access checks

**FR-019 latency diagnosis.** Two observed refresh traces had 7.09 s and 10.42 s gateway wall times, including parallel 6.71 s and 10.17 s container requests and 32 and 34 author composite-key writes. Spans identify stages, not individual SQL durations or device latency. Prefer eliminating duplicate work to returning unfiltered results on a speculative short timeout.

The December 13 review covered 114 reviewed catalog URLs plus 17 disjoint publisher-index URLs. Verified public bodies existed for 123. Only 79 of those had a Jev pass. Applying a high score requirement to all free extraction would lose many readable articles. Apply it only to billable attempts. The 17 index links all lacked excerpts even when the card format supported one. Preserve publisher descriptions up to the existing batch limit.

Among 389 standalone, passing excerpt records with standalone probability of at least 0.70, 99 scored at least 0.75. Adopt this as an initial spending cutoff. These data include earlier model versions and are not a forecast. Recheck on the current version with actual verified public yield. Repeated high scores do not justify daily retries on the same subscription page.

Use the existing single-page basic Firecrawl route, shared UTC reservations and an additional seven-day hold on a repeated URL. Avoid paid search, map, browser actions, custom credentials and retry loops. The credit records measure attempts independently of whether the reader can use the result.

### FR-020 · Sizing and failure modes

The 2026-12-12 snapshot contained 814 items. Of 99 historical scores meeting the numerical and format gates only 22 were on reviewed paths. Of those, 20 already had proof. The other 77 are untested and cannot be counted as paid demand. The active media catalog saw 46, 16, 24 and 54 high-scoring first discoveries on December 9–12. The bulk bibliography is separate. Allow 100 attempts on a busy day and at most 1,500 per 30 UTC days with no guaranteed minimum. Avoid multiplying budgets across aliases. Reserve before sending on at-least-once queues. R2 metadata edits change object versions, so bind acceptance to the actual article evidence and daily run, not unrelated edits. See https://developers.cloudflare.com/queues/reference/delivery-guarantees/ and https://docs.firecrawl.dev/features/scrape .

Production inventory before cutover had 1,133 author profiles, 717 HTTPS primary feeds and 18 exact matches to an active pollable public source. Bibliography source URNs intentionally differ from curated media URLs. Do not assume the media scheduler refreshes these feeds. Respect explicit withdrawals, ambiguous profiles, host restrictions and the distinction between a rolling feed and a complete author snapshot.

At the 04:05 UTC intake check on December 13, 18 newly discovered works were in a provisional pool of 576 recent records. At an estimated 106 slots, UUID order admitted only two of the 18. Sorting by discovery time first admitted all 18. These are read-only prefilter counts before URL validation and scoring. The earlier live Rising response also contained eight old or undated articles during cutover.

In the first run, seven of nine Medium feeds returned HTTP 429 under a fixed eight-second spacing. With nine feeds, a five-minute interval uses the first 40 minutes and leaves 20 minutes for acknowledgments and recovery before media collection. Ten of the first 110 Substack feeds were also rate-limited. The new distribution is a pacing decision, not an assumed publisher quota.

All three invalid_feed outcomes in the December 13 04:00 UTC production intake were reproducible on public HTTP 200 XML responses. The 2,000,000-byte transport cutoff produced an unfinished XML element below the parser's separate character limit. Ending at a complete entry yielded 43, 33 and 50 parseable entries with a 50-entry review limit. These are metadata samples, not newly admitted works.

The first unattended publisher collection included a synthetic HTTPS identifier for five editorial works because only the URL scheme was checked. The address returned 530. Separately, an otherwise valid RSS document had blank lines ahead of its XML declaration. The stricter validator in D9 rejected the untrimmed input while the parser used normalized input. The normalized XML yielded 22 entries and ten candidates at the source's configured limit.

### D11 · Origin concentration

One exact destination occupied 52 of 96 admitted recent works on December 13. All 54 requests to its article pages returned HTTP 403 across the three contributing lanes. A permanent blacklist would discard later recovery. A post-limit filter would waste the freed slots. Apply a reversible restriction inside the existing bounded selection, only on unanimous evidence including the recent lane.

### D12–D13 · Scheduled intake findings

On December 13, 13 media titles changed after Jev. Five accepted, verified articles lost eligibility and one high-scoring recovery was rejected. One publisher supplied an author credit in its HTML title. Replacing scored text or weakening the fingerprint would make the two stages disagree. Of 459 direct proofs, 132 belonged to downgraded or uncertain work and two to other formats.

A plain RSS subscription with an independent_blog directory label can still be hosted on Substack. Public channel probes returned the Substack generator under independent domains. The directory alone missed them. Existing author feed parsing already treats an exact channel generator as a platform signal. Use it consistently and preserve positive evidence through missing and not-modified responses. A /p/ path by itself is inconclusive.

A read-only follow-up to the 13 December run verified three first-party feeds whose HTTPS permalinks end in a slash. Stripping it produced an HTTP downgrade on all three sampled links. The addresses actually supplied by the feeds returned public articles of 1,082, 2,817 and 1,373 words. Of three other publishers returning a permanent www redirect, two target documents passed normal validation and one was rejected. These observations support preserving publisher addresses while keeping all access checks.
