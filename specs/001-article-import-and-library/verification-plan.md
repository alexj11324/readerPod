# Verification Plan: Article Import & Unified Reading Library

**Feature**: `001-article-import-and-library` | **Date**: 2026-12-06 | **Spec**: [spec.md](spec.md)

Per the [ReaderPod Constitution](../../.specify/memory/constitution.md), **local real-environment acceptance precedes CI**. Build-green status or mocked screenshots MUST NOT substitute for real device/simulator runs and real English long-form articles.

## 1. Real-Environment Verification Matrix

| ID | Scenario | Target Environment | Verification Method & Required Evidence |
| :--- | :--- | :--- | :--- |
| **VP-01** | **Real English Long-Form Import & Offline Reading** (`SC-001`, `SC-002`) | Real iPhone & iPad simulators/devices + Staging CF/Django | Import 20 real public English long-form articles (Substack, essays, technical blogs, news). Verify >= 90% clean structured `ContentBlock` extraction with deterministic `locator_id`, preserved headings/links/quotes/images. Enable Airplane Mode and open saved articles; attach screen recording + benchmark table. |
| **VP-02** | **Paywall & Parse Failure Fallback** (`FR-005`) | iPhone & iPad + Backend | Import a known paywalled URL (HTTP 401/403) and a JS-only unparseable URL. Verify zero paywall bypass attempts, `extraction_status = fallback_web`, and one-tap open in `SFSafariViewController`. |
| **VP-03** | **Duplicate URL Idempotency** (`SC-003`) | Backend + iOS/iPadOS | Import the same URL 3 times (including `utm_source` / redirect variants) with tags and reading progress set. Verify exactly 1 `LibraryItem` row exists and existing tags/progress are untouched. |
| **VP-04** | **SSRF & Zone A/B/C Tenant Isolation** (`SC-004`, `FR-006`, `FR-010`) | Backend (`pytest`) + Staging R2 | Attempt imports of `127.0.0.1`, `169.254.169.254`, `10.0.0.1` (must return `400`). Verify User B cannot read User A's Zone B `LibraryItem` or Zone C private R2 object, and private articles never appear in Zone A queries. |
| **VP-05** | **iPhone vs. iPad Native UX & Offline Share Queue** (`SC-006`, `FR-011`, `FR-012`) | Real iPhone & iPad simulators/devices | Capture screenshots/recordings of: (a) iPhone native tab bar + Share Extension offline save -> reconnect auto-sync; (b) iPad multi-column `NavigationSplitView`, Split View, and keyboard shortcuts (`Inbox` -> `Queue` -> `Archive` + offline search). |
| **VP-06** | **RSS Incremental Ingestion, Backoff & Unsubscribe** (`FR-009`) | Staging CF Cron/Queues/Workflows + iOS | Subscribe to real public RSS/Atom feeds; verify deduplicated delivery to `Inbox`, exponential backoff + health indicator on simulated 404/500 feed, and unsubscribe preserving `Queue`/`Archive` items. |
| **VP-07** | **Accessibility & Polish** (Constitution Principle V) | iPhone & iPad | Verify Dynamic Type (up to AX3), VoiceOver navigation, Dark Mode, and Reduce Motion on Library and Reader screens with screenshots. |

## 2. Cloudflare Deployment, SKU, Credit & Cost Verification Gate (ADR 0001)

Before promoting `001-article-import-and-library` to production, record measured values in `docs/adr/0001-cloudflare-django-postgresql-topology.md`:
- **CF Containers**: Cold-start p50/p95 latency, warm API p50/p95 latency, idle hibernation behavior, concurrency ceiling.
- **PostgreSQL**: Django migration + `transaction.atomic()` round-trip latency from CF Containers to chosen non-AWS managed PG host.
- **Queues / Workflows / Cron**: Retry behavior, idempotency under duplicate delivery, DLQ inspection, zero always-on polling processes.
- **Cost & Credit Model**: Verified SKU list, exact Cloudflare credit applicability, and projected monthly run-rate at 100 / 1,000 / 10,000 users **after credits expire**.

## 3. Baseline Measurements Template (`SC-005`)

Populate during `T026` before locking hard production SLAs:

| Metric | Measured Baseline (p50 / p95) | Sample Size | Notes |
| :--- | :--- | :--- | :--- |
| Extraction end-to-end latency | *TBD in T026* | 20 real EN articles | Includes fetch + parse + R2 write |
| Local offline cold-open latency | *TBD in T026* | 20 real EN articles | iPhone & iPad |
| Offline full-text search latency | *TBD in T026* | 500 cached articles | EN + `zh-Hans` |
| Average R2 payload size / article | *TBD in T026* | 20 real EN articles | JSON blocks + cached images |

## Joined reading lifecycle

Run the [joint scenarios](../002-discover-and-cold-start/verification-plan.md) against saved, offline and unsaved paths. Verify actual second-device readback, not just optimistic state.

## Reuse of an existing readable save (#9)

Run the standard `import-ssot.test.mjs` and `test_library_api.py` suites. An ordinary Clerk import replay must return the exact saved receipt with no origin request, provider call or new Library/job row; an internal miss preserves normal extraction. Verify empty body, wrong owner, recognized wrapper, private capture and unsupported backend have no new positive path. The same owner’s stored article metadata and content keys remain unchanged on replay; a wrapper follows normal resolution and final-publisher checks. These tests do not authorize a live import or provider replay.

Test the bounded handoff with a deterministic delayed lookup: after the existing Edge import watchdog forwards the normal Django import, releasing the old internal read must not start an origin fetch. Also exercise the ordinary Clerk bearer without a Worker-generated owner ID; the internal read checks the existing profile and must not create one on a miss.

Add the opposite race: while an admitted Edge origin request is active, expiring the pre-origin watchdog must not launch a concurrent Django import; release the origin fixture and check that the normal single handoff uses the resolved URL. In migrated PostgreSQL, deliver an authorized readable public result to the same owner and idempotency key after a transient `TimeoutError`; the original failed job and Library item must recover without new rows. Reject unreadable, wrong-owner, mismatched-URL, already-ready, and untrusted results without overwriting stored content. Two independent requests with the same owner and URL must additionally demonstrate a single cross-request origin admission before marking #9 complete.

Isolated exact checkpoint `600ff6a`: Worker typecheck, mounted import SSOT 5/5, and full Django Library API 20/20 on synthetic Linux PostgreSQL 17.12. Hosted checks and deployment are separate acceptance steps.

## Confirm a readable article save (#354)

Run `backend/apps/library/tests/test_library_api.py` and `backend/apps/library/tests/test_import_processing.py` against isolated migrated PostgreSQL. Check metadata-only or unsupported web results (including canonical article metadata persistence), image-only blocks/Markdown, missing/corrupt or stale-edition stored Markdown/sidecar/JSON payloads, ordinary first save of already captured readable public content, exact same-owner body reopen, and other-owner refusal. The stored-pointer case must not call the publisher. Existing queued/fallback rows are not completed saves; HTTP 201 acknowledges submission only.

Separately on an eligible native candidate, exercise two signed test owners, no confirmed Saved state or link-only fallback save on denial/storage failure, unchanged existing `LibraryItem` fields (`state`, `is_favorite`, `is_pinned`, `tags`, `note`, `progress_ratio`, `progress_locator_id`, `read_completed`) and `Highlight` annotations (`highlight`, `note`, `bookmark`), actual reopened article bytes, and an authorized offline cache reopen without an extra origin request or Library insert solely from reading.


#### #9 owner-scoped source admission

- Across independent gateway and direct Django requests and PostgreSQL connections, the same authenticated owner and normalized submitted URL acquire one origin attempt, including when the client uses a new idempotency key. Other owners do not share attempt or receipt.
- A foreground request has a bounded deadline. The admitted work can complete in the background; the same original request can settle the original Library item/job, and replays return that receipt. An unavailable or ambiguous result never hands source acquisition to Django or permits another attempt.
- Reusing a pre-claim idempotency key associated with a different URL returns a conflict without reserving the new URL. A forged internal marker, different owner, different submitted URL, or wrong key cannot settle the attempt. An already readable body is not overwritten; authorized private imports retain their own path.
- Run Worker fixture tests with outbound networking disabled, plus the Django test_origin_attempt_is_single matrix on PostgreSQL 17. A SQLite replay pass does not prove concurrent PostgreSQL admission. A synthetic fixture does not prove deployed Cloudflare background execution.

- A trusted cached or pre-extracted body without the origin-grant header is not an owner of a pending attempt. It can complete its own admission or repair a settled exact-key timeout, but cannot create another job/item for a claimed URL or bind that key to a different URL. The original claimant can still complete and replay its receipt.
