# Discover catalog admission and withdrawal

## FR-021 acceptance

Once an article has entered `discover/publication/v1/current.json`, its version survives feed changes, inactivity, failed polls, repeated imports and the old proof deadlines. An administrator can explicitly withdraw the exact article or source. Another article on the same host remains available. A concurrent publication must survive a stale administrator write. Keep private records, unread state and podcast handling independent.

## Worker and Django contract

The [daily reading contract](daily-reading.md) distinguishes candidate metadata from published articles. A catalog row, score, `public_full` access state or private save alone does not establish admission. The Worker excludes published and withdrawn URLs before it requests first-admission checks or performs remote work. Django keeps the existing bounded, authenticated metadata and first-admission checks. These checks continue to exclude unauthorized, withheld and private candidates.

`POST /v1/discover/catalog/reading-candidates` retires its hourly `purpose=revocations` operation. A valid authenticated legacy request returns HTTP 410 with `code=reading_revocations_retired`, `Cache-Control: private, no-store` and no catalog query. A caller must treat this as unavailable. Missing Worker credentials still return 401. The remaining lanes and successful response shapes are unchanged. Pair this change with the Worker that stops polling and preserves withdrawals.

The retired operation returns the following JSON error schema.

```json
{
  "type": "object",
  "required": ["code", "message"],
  "properties": {
    "code": { "const": "reading_revocations_retired" },
    "message": { "type": "string" },
    "request_id": { "type": ["string", "null"] }
  }
}
```

## Explicit edits in Django Admin

Only a change to an existing article's explicit rights withdrawal/restriction state (`withdrawn`, `partial_preview`, `access_restricted`, `authorized_private_full`) or an explicit source withdrawal (`is_withdrawn`) removes approved articles from `discover/publication/v1/current.json` and records `withdrawn_article_digests`. Marking `is_dead_link`, `is_suppressed`, or `triage_action=suppress_from_discover` changes catalog/display state only and MUST NOT read, write, or withdraw the R2 publication. Use the saved public article identity or the original source UUID and exact feed transport digest. A feed pause, new feed metadata, temporary failure, direct catalog replay or changed title triggers no publication read or write. The public edition contains no private library or user data.

Remove matching article rows, adjust `item_count` and merge the lowercase SHA-256 digests of their UTF-8 canonical URLs into the optional `withdrawn_article_digests` array. Keep every other field, including the independent recommendation ledger. Update this single official object using its [strong ETag](https://developers.cloudflare.com/r2/api/s3/conditional-operations/). Preserve even the last withdrawal when the list becomes empty. Missing authority, malformed data or a conflicting write must fail the edit visibly. Retry the explicit edit against the latest edition. A committed withdrawal stays in force if a later database commit fails. No automatic repair or re-admission is authorized.

## Verification

Exercise the authenticated admin form with a historical edition, two feeds on the same host, an unrelated article and an existing withdrawal. Verify that repeated edits, non-admin requests and automatic updates issue no publication writes. Simulate a concurrent change and confirm the database edit rolls back. Exercise retired requests without database queries and retain first-admission denial tests.
