# Issue #12 verification plan for Substack RSS

**FR-008 evergreen recommendations.** Run the same dated stories from `evals/discover-evergreen.json` through the Django scorer and the Worker shelves. Hold quality and interests constant. Compare the fraction of initial freshness retained, since the two rankers use different scales. Vary input order and age, including articles several years old. Check that old essays stay eligible and fresh essays win on otherwise equal evidence.

**FR-019 refresh.** Run Django discovery tests and Worker typecheck/tests. Compare a seeded full feed to the authenticated projection; assert identical consumed cards, dismissals, saved flags and disabled preferences. Inspect captured queries for discarded rails and article bodies. Count by-key writes on warm canonical hits, verify the live author and test stale and aliased keys. Benchmark the same isolated 303-card fixture before/after (report query counts and synthetic timing separately from production). Confirm the normal signed-in merge still checks readable URLs and retains its malformed/unavailable backend fallback.

**#405 retired publication path.** With synthetic raw-only state and no official object, verify typed unavailable and no raw read by the serving path. Run an ordinary acquisition tick and verify no write to the official key before the canonical publisher; then complete the queued cycle and verify the official edition, while retaining eligible older content and existing withdrawal/CAS behavior. Confirm the exact automatically deployed versions with passive readback only.

[FR-014 and acceptance criteria](spec.md#issue-12-acceptance-for-substack-rss) apply to acquisition of author bibliographies. Reader-initiated article imports, access controls and other publishers' acquisition rules remain unchanged.

## Regression checks

For 5-Min Reads, replay the same article IDs from `ios/Tests/DiscoverReadingTime.json` through the Worker and iOS feed decoder. Vary card order and section page size. Verify that every quick read survives the round trip, six-minute and untimed articles stay eligible for general recommendations, and no longer item fills an empty short-read slot. Check the first feed, continuation pages and the dedicated section.

Run `npm run typecheck` and `npm test` in `infra/`. Exercise these cases for both a hosted publication and a verified custom domain. Record the request destinations and emitted queue messages as well as the resulting works.

| Case | Required observation |
| --- | --- |
| First import with a short feed and a next-page link | All eligible current entries are considered. The next page is never requested. No attempt fills the gap to 20. |
| Shared publication | Only entries with sufficient evidence for the requested writer are admitted. Another writer's work, ordinary posts and comments stay excluded. |
| Feed rotates and gains a new eligible item | The new URL appears once. Replay is idempotent. Entries that rotated out and earlier stored archive works remain readable. |
| Empty or unchanged feed, timeout, 429 or parse failure | No historical fallback, negative authorship inference or loss of existing works. Transient failure remains eligible for RSS retry. |
| Legacy archive cursor, queued continuation or replay | No request for older Substack works and no replacement historical job. A later normal RSS refresh still works. |
| Reader scrolls beyond the current RSS window | Existing stored pages remain accessible. At the local frontier, obsolete Substack cursors alone cannot cause a fetch or an endless continuation. |
| Same author with a second publisher | A Substack cursor cannot cancel the other publisher's valid feed, archive or continuation. Verify the second source's original checks still pass. |

## Real-source acceptance

1. Record the exact runtime revision and observation time. Capture the current public feed, resolved endpoint, status, canonical URLs and byline evidence separately for each publication. Record the prior catalog URL set.
2. Compare newly persisted works with eligible feed entries. Report each missing, extra, duplicate and unattributed URL. Verify all previously stored works remain available after feed rotation. Count a blocked fetch as unavailable evidence.
3. Repeat after a real new item appears. Verify that it is added once, including after redelivery. If no change occurs during observation, report the live update check as pending.
4. Check request and queue traces for zero Substack historical acquisition, including feed pagination, archive APIs, sitemaps, HTML index traversal and search or paid backfill. Check continuity for the other publisher independently.
5. Retain earlier deep-archive results for comparison with the former requirement. Exclude historical Substack URL inventories from the current RSS denominator. A feed returning fewer than 20 eligible works may satisfy this requirement. A successful poll proves no historical exhaustion.

### Operator refresh (#12)

Verify rules-only topics with paid bindings available to the parent, no daily snapshot writes, selective sync, redelivery and unavailable directory behavior.

Test public-only selection, additive decisions, budget cutoff, blocked Firecrawl and partial outbox replay. Check separate media and author receipts after deploy.

Check backend failure, deduplication, sparse updates and coauthors.

Verify cross-runtime parity, old ID compatibility, topic and entity evidence, private exclusions and production counts.

Check publisher hosts, duplicate feed URLs, publication dates, RSS metadata boundaries, disabled sources, Jev selection and the daily candidate ceiling. Inspect isolated R2 completion and PostgreSQL sync receipts after deployment. Roll back by reverting the PR via normal CI. Keep previously imported articles.

#### Public feed probe, 2026-12-12
Two GET passes, the second with the Discover reader user agent, returned parseable feeds for 22 of 33 new publications and seven additional sections. Replaying the second pass through the Worker with enrichment disabled yielded 280 distinct candidates from 29 sources under the isolated ten-per-feed limit. This does not predict the final recommendation count. The scheduled run shares its existing global budget. See `infra/workers/publisher-feeds.ts` for exact URLs.

The Fortune feed included the AI brain fry article and a pinned 2013 entry. Only the former qualified. Nikkei Asia's RDF supplied links and titles without publication dates. Bloomberg Technology and Economics, FT Technology, Guardian Technology and WSJ Technology, World and Markets were current. The old feeds.a.dj.com technology and world endpoints were stale, so the WSJ sections use feeds.content.dowjones.io.

| Not activated | Probe result |
| --- | --- |
| Barron's | Markets feed belonged to WSJ. No verified Barron's endpoint. |
| CNBC, Foreign Policy | HTTP 403 |
| Politico | HTTP 402 |
| National Geographic | Candidate URLs returned 404 |
| Associated Press | Unauthorized, missing feed or homepage HTML |
| CNN | Direct feed unavailable and alternative last updated in 2023 |
| Caixin Global, Los Angeles Times, The Globe and Mail | Connection denied from verification environment |
| Reuters | No verified permitted public feed. Existing author-sitemap restriction retained. |

The Economist section probes returned 402 and NYT section requests were denied. Existing feeds remain unchanged. These are observations on tested endpoints, not claims about every distribution channel.

Regression for #11: serve an alternate feed identity from an indexed lookup. Simulate slow directory reads without changing the user signal deadline or accepting a missing lifecycle response.

Simulate one working and one failing publisher. Replay failures only, confirm successful items are never rescored and verify HTTP and empty-feed diagnostics. Verify sync success receipts after production intake.

Replay public indexes from eleven publishers and test mismatched hosts, redirects, stale results, fake authorship and withdrawal. Verify scoped production reports and sync receipts independently of daily serving. Disable through source lifecycle for rollback.

Initial external index test (2026-12-13 UTC) returned 106 distinct links from 11 domains under a ten-per-domain cap. A successful link check confirms an observed destination, not a successful page read or rights to redistribute. Reuters, AP and CNBC shorteners returned direct publisher locations. Google News returned opaque wrappers and was excluded. Publisher homepages, sitemaps and article HTML are not used by this route.

### Public reading before recommendation (#11)

Exercise long paid HTML, previews, unknown origins, redirects, stale cache, missing proof and personalized payloads. Check production card URLs against fresh cache entries and sample extracted blocks.

2026-12-13 preliminary anonymous HTML sampling used the Worker extractor on public responses. The following counts cover individual accessible article samples and do not establish publisher-wide rights.

| Source | Complete samples at 200+ words |
| --- | --- |
| TechCrunch | 2/3 |
| VentureBeat | 3/3 |
| TIME | 3/3 |
| Al Jazeera | 2/2 (video excluded) |
| The New Republic | 3/3 |
| Guardian Technology | 3/3 |
| National Geographic | 3/3 |

Disable the other 33 recent endpoints and known paywall domains in the polling directory. Fortune explicitly marked the reference article and all ten current samples restricted. Reuters and AP lack automated collection permission. Network failures and inconsistent access metadata remain unverified. No shared or unlocked links qualify. An allowlist for interactive personal extraction conveys no discovery rights.

### Serving verified reading (#11)

Test expired proofs, blocked URLs, R2 errors, mixed backend cards, anonymous ranking, cache reuse and empty supply. Verify deployed article links against R2.

Repeat anonymous checks on the deployed Worker using an internal queue dry run. Allow only reviewed HTTPS targets, no credentials, alternate origin redirects, arbitrary query parameters, paywall workarounds or paid providers. Diagnostic outcomes store the URL digest, check time, reason and word count only. A successful probe cannot activate a source.

### Operator public article recovery (#11)

Local validation passed 24 targeted scenarios, 829 Worker tests and 65 extraction regression tests. TypeScript, AI evaluation and ADR checks passed. Deployment checks remain separate.

Use synthetic gateway responses for zero credits, an explicit 402, incomplete provider data, shared caps, duplicate delivery, 401/403, 429, network errors and invalid returned articles. Assert no requests on blocked, unreviewed, already cached, suppressed and short pages. Verify read-only team checks without sending publisher URLs. Check that Gateway secrets and alias names stay out of receipts. Verify the live Worker via a queue credit check and an ineligible short-article control. Never manufacture production chargeable failures for testing.

### Source retirement across runtimes (#11)

Verify inactive sources survive reseeding, restricted outbound links are skipped and RSS-only records carry metadata-only access. Check production migration and deployed recommendations.

The 2026-12-13 production Worker diagnostic returned 83 outcomes. CNBC passed all three URLs that received 403 locally. VentureBeat returned 429 for all three that passed locally. Retain CNBC dated article paths and pause VentureBeat. The other retained sources passed 16 of 17 article checks in total (TIME, The Guardian, The New Republic, Al Jazeera, National Geographic and TechCrunch). Reject the remaining short TechCrunch article. An anonymous deployed feed sample had 44 distinct articles with matching R2 objects and five podcasts. Three open requests returned verified bodies.

New York Times returned 403 three times. The New Yorker had two conflicting access signals. Caixin Global, Los Angeles Times and Foreign Policy declared all three respective samples paid. The Fortune reference article declared paid. Retain restrictions on all of them. Four rejected single-segment paths need a diagnostic-only retry after deployment. No automated origin checks on AP or Reuters.

### Illustrated public articles (#11)
Test two distinct sources through the same optimizer, a repeated source at a different width, fabricated alt text, repeated captions, matching prose and restrictions. Recheck the anonymous Works in Progress illustrated article that previously kept one of 26 images. Confirm that corrected captions leave prose and reading time unchanged.

Local replay kept all 26 images and 1,011 prose words. The page declared 1,331 words. The reader retained 23 distinct, matched short captions with 311 words, in addition to the prose. The short gallery control with 123 prose words stayed ineligible. Worker tests passed 805/805, extraction regression passed 65/65, and type, AI evaluation and ADR checks passed.

### Gateway and public-index redirect handling (#11)

The Worker compatibility date predates the redirect error default. Check the explicit flag against a local workerd instance, with a successful GET, a rejected 302 and a non-JSON 429. Retain the real HTTP status on an unreadable body and stop on rate limiting. Do not advance the compatibility date or enable new sources.

Wrangler 4.173.1 dry run succeeded. A workerd 2026-12-08 test executed that bundle against a local service with the production compatibility date. Before the flag, all four requests failed during construction. With the flag, the first request returned a balance, the redirect failed closed, the third returned HTTP 429 and the fourth was never sent. Worker tests passed 831/831, extraction regression passed 65/65, and type, AI evaluation and ADR checks passed.

### Jev before Firecrawl (#11)

Use local publisher and Gateway fixtures for high scores, a changed title, revised description, a stale model, an unassessed record, short text and an HTTP denial. Capture request counts. Exercise both title-only and description evidence. Check a subscription label with a paid response, a contradictory public response and an independently confirmed public response. Confirm unchanged daily limits, unavailable balance, retries, concurrent writes, cooldown and public verification. Verify production using catalog and gateway receipts without forcing a billable call or fabricating scores.

The final Worker suite passed 852 tests. The extraction suite passed 65 tests. TypeScript, the Django and Edge contracts, offline evaluation, ADR, CI workflow and dependency checks passed. Wrangler 4.173.1 bundled the Worker with container rollout disabled. A local workerd instance using that bundle passed ten simulated cases with double delivery. They covered empty credit fallback, low score, stale evidence, a persistent subscription label, confirmed public access, HTTP denial, rate limiting, timeout, a short article and a fresh cached article.

After normal CI/CD, submit the current UTC day to the recovery plan. Check that the report contains only digests and scores for candidates. Confirm unchanged reservation counts. A catalog under an older question set must yield no spend until a current assessment is available. Retry the two active publisher indexes independently and check description coverage against the prior 17 title-only entries.

### FR-020
Verify the Worker-only boundary, keyset progression, active and withdrawn sources, deduplication, Substack exclusions and immutable dates. Exercise the real queue handlers with a controlled origin, R2, Jev and Gateway including replay, transient outage, exhausted balance, quota, no candidate, expiration and a still-paid response. Run Django tests on PostgreSQL, full Worker tests, the API contracts and existing release gates. After CI release, compare the production daily receipt with R2 proofs, PostgreSQL replication, Gateway activity, live anonymous feed, sections, related articles and reading responses. iOS application code is unchanged.

Verify the registered author feed directory, incremental ingestion, deferred claims, RSS-only Substack and safe URL/byline handling in isolation. Compare live intake receipts with the same UTC day's catalog and never infer an author's coverage solely from an active publisher count.

The combined branch passed all 485 Django tests on PostgreSQL 16 with no migrations and all 900 Worker tests. It also passed strict TypeScript, 65 extraction regressions and 34 AI golden cases. Against the dry-run production bundle, workerd passed the ten operator scenarios and an isolated automatic intake with all messages replayed. The separate author stage accepted two RSS metadata rows including a hosted Substack entry. The automatic case collected seven candidates, verified two directly, reserved three slots, recovered two and rejected a still-restricted response. Four verified stories opened through the public Worker handler. One simulated credit rejection led to a provider alias change. No live charge was made by the test.

For cutover, confirm the merged SHA, completed CI/CD, container rollout, 100 percent Worker traffic, deep health and zero pending migrations. Check the two UTC daily summaries, durable metadata replication, verified body count, tag receipts and actual account reservations. Request the feed and open all released public articles in Discover context. Confirm failures remain absent and no reader actions modify the paid ledger.

D7 verifies limited recent results under inverted IDs, deterministic ties, a new arrival after yesterday's page, rejection of stale or unexpected continuations and independent historical progress. Exercise a mixed legacy and automated snapshot with old, undated, future and current publication dates. Compare production recent intake with actual daily selection and check both the feed and Rising section after deployment.

The new regression cases failed against the former behavior. With D7, 488 Django tests passed on PostgreSQL 16, 903 Worker tests passed, and both packaged workerd probes passed. The other contract, governance, dependency, extraction and AI gates remained green.

D8 replays the production platform counts in isolation and checks both small and high-volume pacing. Return 429 with a delay in seconds or an HTTP date. Verify another consumer skips that host until the deadline, unrelated hosts proceed, existing validators remain intact and no paid or immediate retry is attempted. Compare subsequent scheduled results separately from this first pre-change intake.

With D8, 907 Worker tests passed alongside both workerd probes, TypeScript, contracts, extraction, governance and AI checks. A 391-feed replay spaced nine shared feeds five minutes apart. The 219 hosted and custom newsletter feeds shared one queue schedule and the final dispatch was due at minute 40. Cross-consumer tests verified a one-hour publisher pause, retained validators and an independent host. The first live intake used the earlier schedule. No improvement in the live rate-limit count is assumed.

D9 checks a multibyte split, Atom and RSS, multiple network chunks, a feed exactly at its limit, invalid short XML and partial JSON, lack of any complete entry, reader cancellation and timeouts. Confirm that only the complete recent item reaches the append endpoint. Recheck all three affected public sources with the same reader without rerunning a production intake, and distinguish that probe from the next scheduled collection.

The prior transport failed the oversized intake regression with zero accepted entries. The bounded XML reader admitted only the complete item, kept the failed feed's validator unchanged and made no additional requests. Real read-only XML samples from mtlynch.io, stephendiehl.com and thomasrigby.com returned 43, 33 and 50 parseable entries. These samples did not modify the production intake. All 913 Worker tests, strict TypeScript, API contracts, 65 extraction cases, 34 AI golden cases, packaged workerd probes and supply-chain checks passed.

D10 must exclude HTTPS editorial and bibliography identifiers from both projections, keep valid feeds and lifecycle vetoes, leave database records intact, and accept leading whitespace with the existing validation and no partial entries. Inspect actual published and failed sources independently from the next scheduled run.

Both new regression tests failed before D10. The revised directory and parser passed 489 Django tests on PostgreSQL 16 with zero migrations and all 914 Worker tests, plus strict TypeScript, the API contracts, extraction and AI suites, and both packaged workerd probes. A public London Review of Books feed sample produced 22 entries with ten eligible candidates under the normal source limit. The live intake occurred before this fix, so no extra articles are counted for that sample.

### D11 · Bounded origin recovery

Prove the threshold, duplicate handling, mixed outcomes, missing receipts, incident recovery, UTC expiry and private report with Worker fixtures. Run PostgreSQL coverage for alias normalization, independent subdomains, tie order, eligibility, malformed requests, bounded query count and unaffected history and verification. Compare the same read-only inventory with and without the restriction and leave today's immutable run untouched.

### D12 and D13 · End-to-end eligibility

Exercise asynchronous title and summary updates including missing descriptions, unchanged and revised feeds, replayed metadata and legitimate changes to display assets. Prove that skipped items remain accounted for, require zero page downloads and cannot enter recovery. Exercise direct and custom Substack feeds, empty and 304 responses, old queued tasks, redirects, author attribution and negative lookalikes. Verify the declared custom channels using public RSS only. After deploy, check the actual feed, complete public reading and removal of newly classified RSS-only hosts without replaying a production job or historical purchases.

### D14 · Shared publication identity

Use an isolated PostgreSQL registry to submit two different writers using the same homepage and site-wide feed. Cover an occupied root with twelve unsigned works, its duplicate, a Substack feed with zero works, root aliases, an independent profile with verified work and ordinary snapshot pruning. Verify that neither owner, editorial data nor library saves change on rejection. Exercise overlapping daily and historical writes, including custom Substack aliases. Verify the Worker stores an idempotent refusal separately, still retries other errors and accepts a later proven generation. Use local fixtures only.

### D15 · Publisher HTTPS permalinks

Exercise the real feed parser and scheduled worker. Verify a declared trailing slash, a permanent first-party www redirect followed by a slash, response canonical identity, unchanged stored links and failure on alternate paths, protocols, domains, blocked destinations, temporary aliases, loops, query strings, false declarations and login prompts. Assert that an alias cannot trigger a paid fetch. Check representative public publisher URLs anonymously without re-running production acquisition.

On 13 December the parser, collection and reading tests reproduced lost feed slashes and refused www transitions. The metadata regression separately reproduced an HTTPS downgrade. All five focused checks and the earlier deferred-item regression pass after the fix, together with 947 Worker tests, 65 extraction cases and 34 AI golden cases. The packaged workerd test covered automatic and operator recovery without live charges. An anonymous replay against six public examples returned five verified articles on their original IDs and one denial. No production replay or new paid call was made.

## Joined reading lifecycle

Use the same pinned source and matched peers. All test identities and media must be isolated. Do not use production credentials, live model calls or a user's Keychain.

1. **Identity and purpose.** Use distinct public/private saves with the same URL, different notes and annotations. Exercise app and share import, reconnect, acknowledgement loss, concurrent refresh, archive, explicit deletion and local Undo. Preserve the unrelated sibling, conflict and intentional clear. Confirm no automatic external classification of unknown or private text; old raw-body calls stop before cache or provider. Inspect safe telemetry.
2. **Reader journey.** Test a quick exit, short article, long partial read, sheet, background pause, resumed finish, restore/find jump, transcript seek, and partial or paywalled preview. Assert real dwell, independent status receipts, two genuine revisits versus replay, no implicit save, Mark Unread, stale offline position and recovery. Verify Profile → Recently read after an account switch and on a fresh second device. For a deleted first-page save, require stale-token restart with no skipped work. Require real actions and independent Apple visual and accessibility review.
3. **Discovery.** Exercise guest and signed Home, every section and Related under 0/95/96/97/213 completed, genuine empty, authority failure, topic and preference changes, cancellation, revoked proof, mutable pages and old peers. Require sparse continuation without repeats, no authorization fallback, truthful labels and latency from pull to actual presentation.
4. **Coverage.** Use more eligible work from a single source than one issue and one window, including old and delayed intake, overlapping review, repeated delivery, stale ownership and withdrawal during verification. Demonstrate full traversal and truthful counters. Require an independently authorized publication owner and representative isolated mixed read/write p95/p99 before activation.
5. **Release.** Run supported PostgreSQL and Apple gates, including migrations on an approved isolated store, lock ordering, concurrent replay, old data and offline reconciliation. Require signed paired release and compatible rollback tests. Do not promote based on isolated synthetic checks alone.

### Ordinary entrance and Apple holds

Use the real scheduled and queue callbacks, not a direct observer invocation. Feed a registered ordinary RSS source 51 distinct admissible metadata records, two scheduled days (200 then 304), and a 10-item assessment budget. Check actual directory, status, reading-candidates and catalog responses. The held path currently commits 10 distinct works on both days with two successful sample ledgers. The required result is 51 distinct metadata identities received and traversable for review, not 51 assumed qualified or published, and no second assessment from redelivery. An isolated 25/25/1 receipt test is not evidence the schedule did this. Test stalled and reordered editions, worker restart, lost receipt, a competing same-page commit, source and alias revocation, obsolete client fields and rollback. Prove fairness across busy and quiet sources. HTTP success and generic health cannot be sign-off.

On an approved isolated Apple runner follow ios-ci.yml: generate from ios/project.yml with XcodeGen; verify ReaderPodApp's Debug compilation conditions include DEBUG and its source graph contains AuthorDetailView and AuthorEssayRowView. Build the generated Debug app and extension with the effective Swift 6 and warnings gates. Exercise FastCore and RuntimeAPI using synthetic owners and accounts without personal keychains. Include clean-install restoration, interrupted import and session completion, visible UI and Apple accessibility checks. Run the repository's distinct diagnostics, including separate ASan and TSan and a clean Release baseline. Do not count Linux source inspection as Apple execution. Use disposable PostgreSQL 16 for the corresponding migration, transaction-order, alias-creation race, concurrent replay and compatibility tests; in-memory SQLite is only a logic check.

### Daily catalog read and checkpoint recovery

A default R2 catalog read may describe the complete object with range metadata. Treat it as complete only when the offset is zero, the range length equals the object size, and the received byte count matches. Keep the exact object identity and conditional-read checks. Verify that an interrupted daily run keeps accepted stage receipts and dispatches only missing work; removed items cannot be fetched or published from an old selection.

Verify the scheduled catalog read in a local workerd isolate before rollout, without transporting the R2 object through JSON or a host proxy. Native absolute ranges may include an own `suffix` field whose value is `undefined`. This is not a suffix read. Reject every defined suffix (including zero and null), a wrong key, an incomplete span, or a short body. Pin the existing compatibility flags, keep real queues and providers disconnected, and expect exactly one local cycle handoff for a valid current-day catalog. A failed tick logs only a fixed phase and failure code; the inbox poll remains independent.


### Complete author read-through

With a disposable Worker queue and catalog, open an old complete author by ID and by name, hydrate its Discover card, and extract an article bearing the same author. Expect existing profile fields and no new enrichment job. Keep a missing-author control and require one bounded job for repeatedly viewed incomplete input. A sparse record with `bibliography_exhausted=true`, current discovery and precision versions, no unresolved direct article or archive cursor, and no open cross-platform source stays closed without scanning its whole archive. A pending archive cursor is a positive repair control. A failed `cold_start_zero_verification` stub cannot queue from article or Discover views; direct profile reads may get one non-forced repair after the 24-hour freshness window. Repeat the read through another article URL inside the 24-hour cooldown and require no second job even when the earlier repair found nothing. An old profile retains the short HTTP cache policy without claiming active refresh. Collect new RSS work without re-enriching that existing author. Preserve explicit correction and existing transient-failure handling. Count actual queue writes and outbound requests using synthetic sources; do not report a vendor cost from queue admission.

### Mixed author collections (#12)

Run `test_author_provenance.py` on PostgreSQL and Worker author suites including `author-coverage.property.test.mjs` and `author-replay.test.mjs`. Exercise omitted and conflicting bylines, late coauthors, match positions around 1,000, overlapping pages and complete reconciliation. After rollout inspect the deployment record and existing read-only author responses. Do not start a paid enrichment or mutate publisher data for a smoke test.
