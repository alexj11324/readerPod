# Feature Specification: Discover and Recently Read

**Feature branch**: `feat/discover-recently-read-1214` · **Created**: 2026-12-14
**Input**: Hide articles already read from Discover; make even unsaved reads retrievable from the avatar under **Recently Read**.

## User scenarios & testing

### US1 – Continue discovering, not rereading (P1)
As a reader, I want a story I actually opened to stay out of recommendations after I go back, refresh, or relaunch.
1. Given a real article shown in multiple sections, when its readable body becomes visible, then it disappears from all Discover placements, including local fallback and repeated URL variants. A new ranking or card ID does not restore it.
2. Seeing, saving, dismissing, or tapping a card that never displays readable content does not add a read. Opening a genuine article and skimming is sufficient. A skeleton, preview summary, blocked handoff or error alone is not.
3. Marking a saved article read also suppresses it. Explicitly marking it unread restores eligibility, subject to normal feed filters. Neither action is a recommendation dislike.
4. If nothing remains, explain that there are no fresh picks. Never reset preferences or replenish with already read stories to fill the screen.

### US2 – Reopen from the avatar (P1)
As a reader, I want **Recently Read** in Settings on both iPhone and iPad, even before any reading minutes are recorded.
1. Starting empty shows guidance. Read A without saving, then read B from the library. The list is B, A. Reopening A moves it to the top once; it does not add A to Queue.
2. A saved entry opens its library copy; a transient article reopens through the existing reader and extraction path. If unavailable, show the normal reader failure path without advancing its timestamp.
3. Filtering Discover does not remove anything from Queue, Search, saved items or author pages, advance completion or start audio.

### US3 – Own private history (P1)
As a reader, I can remove or clear my local reading history, include it in my own export and keep it separate from other accounts.
1. Switching identity never transfers one reader’s history to another. Sign-out and account erasure clear local history.
2. History survives relaunch of the same account without depending on connectivity, entitlement, or personalization. Clearing history does not delete articles or clear recommendation feedback.

## Clarifications (2026-12-14)
- “Recently read” is the requested label, title-cased per the existing English Settings rows. “Read” for recency means a reader visit with actual text, not a scroll past a card or a 100% completion threshold.
- The feature records activity on this device. Existing library progress is not proof of the owner or time of an unsaved read. Do not invent past visits or silently upload browsing history.
- Ranking, daily publication size, impressions, cloud sync implementation, and media-only listening history are separate concerns.

## Requirements
- FR-01: Use stable article identity, not title, row, feed slot or save identifier. Repeated activity must be idempotent and sortable by last actual visit. A case-sensitive path or query must not be merged merely because it looks similar. Older reads remain suppressed beyond the legacy 250-timestamp window.
- FR-02: Filter real and cached recommendation surfaces, independently of personalization and dismissals.
- FR-03: Offer a native, accessible entry, empty state, list, navigation and revisit for library and unsaved web articles.
- FR-04: Keep account-local, exportable and erasable metadata; do not persist an additional article body, send new analytics, or weaken access checks.

## Success criteria
For two readers and overlapping catalogs, zero previously read cards in Discover, zero saves caused by opening, zero false visits from failed opens, exactly one row per article in most-recent-first order, and zero cross-account rows. Verify the shared phone/tablet flow with live rendered content separately from store-level tests.
