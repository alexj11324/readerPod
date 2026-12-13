# Queue-only free refresh

The operator sends `{"kind":"discover_free_refresh"}` to the existing import queue. The Worker ignores any supplied source or provider options. It reads the active public source directory, applies feed rules, and writes an isolated snapshot under `discover/free-refresh/<message-id>/`. A complete marker confirms outbox submission only. Verify each selective sync against its PostgreSQL success marker.

Internal sync keys beginning with `free-refresh:` preserve existing items except for filling missing topics. The internal response reports intentionally excluded rows in `blocked_items`, independently of retryable `skipped_items`. No migration or public client change.

## Jev operator modes

Queue message `discover_jev_refresh` requests public media classification using the shared Jev budget without Firecrawl. The isolated snapshot and sync keys use `jev-refresh`. The `author_catalog_jev` queue message carries ISO UTC since and until timestamps and a zero-based step. Its bounded chain polls the Worker-authenticated GET /v1/discover/catalog/author-pending for up to 50 unassessed public author records at a time. Only title, summary and source metadata enter Jev. Checkpoint decisions before selective sync and stop at budget exhaustion or window end. Never reinstate withdrawn items.

An internal `author_registry_sync` job carries only the UUID in `authorId`. Resolve aliases in R2 at delivery, reject incomplete snapshots and retry unsuccessful HTTP status codes except for the recorded D14 ownership refusal below. A sync receipt records submission time and size. Verify actual work counts independently in PostgreSQL.

## D14 · Author snapshot ownership

POST /v1/authors/upsert accepts the existing Worker generation time and optional explicit work bylines. A public site root, a common feed and an article count confer no ownership of a shared publication. A snapshot lacking independent evidence for an occupied identity returns HTTP 409 with code `author_identity_unverified` and leaves the registry unchanged. The response discloses no previous owner or source URL.

The Worker retains that exact refusal under `authors/sync-quarantine/` by author UUID and snapshot digest. Record only the outcome, fixed reason, generation, time and counts. A refused generation never produces a success receipt. A later, independently proven snapshot can sync. Unrecognized responses, malformed conflicts and failures to record the refusal remain retryable. The recovery queue continues to carry only the author UUID.
