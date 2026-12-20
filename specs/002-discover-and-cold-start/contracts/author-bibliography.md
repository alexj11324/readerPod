# Author bibliography sync (#12)

The existing POST /v1/authors/upsert accepts an optional boolean `bibliography_incomplete` (default false for existing senders). The Worker sends true for unfinished enrichment, pending archive pages, a known unexhausted bibliography or the persisted row limit. Django also treats a batch with discarded credits as incomplete. Valid works can be added or refreshed and the result reports partial enrichment. Missing works remain linked. The normal complete reconciliation path is unchanged.

An identity conflict or an entirely unverified nonempty list returns the existing 409 response. Replaying a partial batch must not duplicate works. No new endpoint, table or publisher access is required.
