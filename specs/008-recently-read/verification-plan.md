# Verification

1. Migrate a v7 database, record two articles, revisit one, reopen the database, remove/clear and wipe across two owner scopes. Verify older delayed activity cannot reorder newer reads.
2. Check new/returning user, full-body visit vs failed/partial/skeleton/exposure, catalog replay with new card IDs, source and author variants, explicit mark/unread/undo, empty state, unchanged Queue/Search and personalization. Review both export formats.
3. Render and reopen an actual long-form article on isolated iPhone and iPad simulators; inspect avatar → Recently Read, failure and empty states with Accessibility/Dynamic Type. Review Figma separately. Record physical-device blockers explicitly.
4. Run thread-sanitized Swift package tests, app tests, lint, architecture and governance diagnostics. No publishing or production operations.

## Evidence boundary (2026-12-14)

- An earlier implementation passed all 186 package tests in 29 suites under Thread Sanitizer, including the migration, ordering and owner-isolation suites. A Debug RuntimeAPI build-for-testing also completed. Neither receipt covers the final URL identity, replay and account-handoff refinements.
- The app-level cases are not reported as passed: no app test or UI run completed. Simulator work was stopped because of Mac resource pressure. Do not boot another simulator or start a build until the specific run is approved.
- Next: recheck RecentlyReadTests first, then RecentlyReadHistoryTests (including >250 articles, different-case saved lookalikes, bulk undo, account change before reconciliation and a delayed feed). On the approved, isolated iPhone, then iPad, use a long real article, a failed open, a reused ID and a distinct lookalike. Verify back navigation does not autosave, "Recently Read" can reopen the cold-catalog article, and the new article order survives relaunch. Confirm accessibility, independent visual review and the required diagnostics before a PR. No cross-device claim.
