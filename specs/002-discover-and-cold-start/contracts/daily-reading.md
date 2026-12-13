# FR-015 · Daily public reading

The default production authority is the existing 05:00 UTC trigger. The quarter-hour trigger resumes incomplete stages. Internal queue jobs identify a day and a digest. They cannot supply arbitrary addresses, exemptions, balances, or a publication decision. The live recovery feature flag and global cost switch are checked before reservation.

## Worker-only catalog selection

Django POST /v1/discover/catalog/reading-candidates uses worker_secret_auth. Request JSON contains lane (recent, priority, archive or verify), optional cursor (UUID string), limit (1–250) and ids (up to 250 catalog UUIDs, verify only). For the three scan lanes return {items, next_cursor, scanned}. Start with an empty cursor. Use deterministic keyset paging and return an empty next_cursor at exhaustion. Verify re-applies lifecycle restrictions by ID without paging. Every row contains id (catalog UUID), canonical_url, title, summary, source_name, source_domain, source_id (active provenance UUID), author_name, published_at, discovered_at, topics, reading_time_minutes, cover_image_url, detected_language and quality_score. No article text, secrets or user data. Only public article metadata from active sources with their first-party destination. Exclude manual decisions, terminal restrictions, withdrawals, suppression, dead links, canonical duplicates and hosted or known custom-domain Substack. Only pass or as-yet unassessed items. Recent includes new public author works published in the last seven days. Priority includes older or undated items with quality_score at least .75. Archive receives the remaining older or undated items. The history API performs no writes. Invalid lanes, cursors and oversized requests fail closed.

## Release approval

Only active public links and a fresh, complete public reading qualify. Pass Jev on the actual metadata. Enforce the existing evidence checks before spending. On any rejected or uncertain response, persist a reason without storing upstream text. For a production failure, disable daily recovery and retain free supply, or roll back via a tested main-branch revert. Leave reservation and cooldown records intact.
