# Implementation plan: Recently Read

**Branch**: `feat/discover-recently-read-1214` · **Spec**: [008](spec.md)

## Constitution check
Stay within the existing SwiftUI iOS/iPadOS app, GRDB persistence (ADR-0003), current account identity, private Zone B, and existing extraction/access policy. No new service, provider, ranking mechanism, parser, auth boundary, or breaking contract. No additional background work, content copy, or dependency. No new ADR required.

## Design
1. Use an additive GRDB migration and per-owner metadata. Keep an indexed in-memory Discover membership projection; no database reads in feed/scroll rendering. Load the active identity at hydration and reconcile when auth changes.
2. Record a visit from real readable prose visibility, not the Open button, card exposure, a speculative fetch or progress ratio. Reuse current completeness checks. Keep explicit read/unread and undo consistent.
3. Apply a shared eligibility predicate at presentation, after catalog fetch/cache application and before picking the hero. Keep negative feedback independent.
4. Reuse native Profile navigation, article reader and transient previews; prefer an existing library item, otherwise resolve live/cached metadata or reopen the canonical link. Expose local removal and export without exposing other identities.
5. Run [verification](verification-plan.md). Respect release review requirements independently of local checks.
