# Requirements Quality Checklist: Article Import & Unified Reading Library

**Purpose**: Validate specification completeness, clarity, constitution compliance, and testability for `001-article-import-and-library` before implementation.
**Created**: 2026-12-06
**Feature**: [spec.md](../spec.md)

**Review Ownership**: This checklist is a reviewer-owned requirements-quality review artifact. Mark an item `[x]` only when the reviewer determines the requirements-quality criterion is satisfied.
**Marker Semantics**: `[x]` means the criterion has been reviewed and satisfied for requirements quality. It does not mean implementation work is complete.

## Product Positioning & Scope Alignment

- [x] CHK001 Specification reflects Matter-first article reading positioning with zero EPUB-first blockers or conflicting legacy constraints (`spec.md` §User Scenarios, §Assumptions).
- [x] CHK002 Launch platform scope is strictly native iOS and iPadOS in a single shared Swift project (`FR-011`, `plan.md`), with macOS and non-Apple platforms explicitly excluded.
- [x] CHK003 Unverified technical candidates (Readability vs. Defuddle, local-only Realm Swift vs. SwiftData/GRDB, managed non-AWS PostgreSQL vendor) are clearly separated from decided baseline choices (`research.md`, `plan.md`).

## Functional Completeness & Edge Cases

- [x] CHK004 Every user story (US1–US3) has an explicit priority, independent test statement, and concrete Given/When/Then acceptance scenarios (`spec.md`).
- [x] CHK005 Key ambiguities (Inbox vs. Queue landing rules, Zone A/B/C isolation, unsubscribe preservation, P0 paywall boundary) are resolved in `spec.md` §Clarifications with zero remaining `[NEEDS CLARIFICATION]` markers.
- [x] CHK006 Failure paths are explicitly specified: paywall 401/403 fallback, JS/parse failure fallback (`SFSafariViewController`), offline Share Extension queuing, duplicate URL idempotency, malformed/failing RSS backoff, and SSRF protection (`FR-002`, `FR-005`, `FR-006`, `FR-009`, `FR-012`).

## Data Integrity, Privacy & Traceability

- [x] CHK007 Deterministic `locator_id` contract (`blk_v1_<index>_<hash8>`) is consistent across `spec.md` (`FR-004`), `data-model.md`, and `contracts/article-import-api.yaml`.
- [x] CHK008 Three-zone privacy separation (Zone A public catalog, Zone B user library, Zone C private authorized full text) is reflected in both DB uniqueness constraints and R2 key prefixes (`data-model.md`, `FR-010`).
- [x] CHK009 Success criteria (`SC-001`–`SC-006`) are measurable, require real English long-form articles and real iOS/iPadOS runs, and measure baselines before locking hard SLAs.
- [ ] CHK010 Phase 0 spikes (`ADR 0001` Cloudflare/Django/PostgreSQL verification, Readability vs. Defuddle benchmark, and iOS local persistence FTS5/App Group spike) are completed and reviewed before `/speckit-implement` begins.

## Notes

- `CHK001`–`CHK009` are satisfied for the Issue #2 SDD walkthrough requirements-quality gate.
- `CHK010` intentionally remains unchecked `[ ]` as an active pre-implementation gate until the Phase 0 spikes and ADR 0001 verification run before coding begins.
