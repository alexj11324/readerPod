# Issue #12 verification plan for Substack RSS

[FR-014 and acceptance criteria](spec.md#issue-12-acceptance-for-substack-rss) apply to acquisition of author bibliographies. Reader-initiated article imports, access controls and other publishers' acquisition rules remain unchanged.

## Regression checks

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

Exercise phone and tablet width, AX3, light/dark, no tags, long and multilingual tags, collapsed/expanded counts, saved tags, and compound topic reasons. Verify full tag search independently of previews.
