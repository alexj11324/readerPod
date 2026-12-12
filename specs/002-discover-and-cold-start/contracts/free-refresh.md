# Queue-only free refresh

The operator sends `{"kind":"discover_free_refresh"}` to the existing import queue. The Worker ignores any supplied source or provider options. It reads the active public source directory, applies feed rules, and writes an isolated snapshot under `discover/free-refresh/<message-id>/`. A complete marker confirms outbox submission only. Verify each selective sync against its PostgreSQL success marker.

Internal sync keys beginning with `free-refresh:` preserve existing items except for filling missing topics. The internal response reports intentionally excluded rows in `blocked_items`, independently of retryable `skipped_items`. No migration or public client change.

## Jev operator modes

Queue message `discover_jev_refresh` requests public media classification using the shared Jev budget without Firecrawl. The isolated snapshot and sync keys use `jev-refresh`. The `author_catalog_jev` queue message carries ISO UTC since and until timestamps and a zero-based step. Its bounded chain polls the Worker-authenticated GET /v1/discover/catalog/author-pending for up to 50 unassessed public author records at a time. Only title, summary and source metadata enter Jev. Checkpoint decisions before selective sync and stop at budget exhaustion or window end. Never reinstate withdrawn items.

An internal `author_registry_sync` job carries only the UUID in `authorId`. Resolve aliases in R2 at delivery, reject incomplete snapshots and retry unsuccessful HTTP status codes. A sync receipt records submission time and size. Verify actual work counts independently in PostgreSQL.
