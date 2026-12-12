# Queue-only free refresh

The operator sends `{"kind":"discover_free_refresh"}` to the existing import queue. The Worker ignores any supplied source or provider options. It reads the active public source directory, applies feed rules, and writes an isolated snapshot under `discover/free-refresh/<message-id>/`. A complete marker confirms outbox submission only. Verify each selective sync against its PostgreSQL success marker.

Internal sync keys beginning with `free-refresh:` preserve existing items except for filling missing topics. The internal response reports intentionally excluded rows in `blocked_items`, independently of retryable `skipped_items`. No migration or public client change.
