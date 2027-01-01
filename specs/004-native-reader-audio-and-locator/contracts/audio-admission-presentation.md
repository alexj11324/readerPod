# Audio admission presentation (#1100): existing wire interpretation only

The Workers quota ledger and synthesis API remain authoritative. This document does not change authentication, plan entitlement or request/response schemas. The existing shared client decoder is reused; #1099 Folio/HN and regular translation behavior is unchanged.

| Wire or local status | Interpretation and allowed action |
|---|---|
| Local absent lease | Sign in via the existing route |
| Local unverified membership, pending or unavailable | Verify membership, not checkout; refresh only the current account, retain current item, no automatic playback |
| Local confirmed lower tier | Existing appropriate paid-tier action |
| 401 | Existing reauthentication action; no automatic retry |
| 403, including `UNKNOWN_SKU` | Voice request declined; no sign-in, retry or plan inference |
| 402 `TIER_REQUIRED`, compatible explicit paid `required_tier`, known lower `current_tier` | Existing plan selection for that tier |
| Other opaque/malformed/contradictory 402 | Voice request declined; no guessed tier, retry or alternate synthesis |
| 402 recognized `QUOTA_EXCEEDED` (Frontier or monthly reason) | Actual allowance state; distinguish Trial Frontier from Pro monthly; optional explicitly recommended higher plan only, no guessed recommendation |
| 429 recognized daily quota | Daily allowance; retain actual retry timing |
| 429 pacing | Temporary rate limit; retain actual retry timing, no checkout |
| 503 `MEMBERSHIP_UNAVAILABLE` body/header | Membership verification unavailable; existing recovery, not Free |
| Genuine recoverable transport/session verification failure | Honest recoverable failure, no invented expiration |

`required_tier` on a quota response is a recommendation, not an entitlement denial. Existing Standard fallback may proceed only under its unchanged access and capability conditions. The stopped-state text never states that playback continued. Direct source audio is not a paid synthesis admission request. No new endpoint, quota, plan, purchase, provider, persistence or account scope is introduced.
