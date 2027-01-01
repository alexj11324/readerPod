# Existing wire contract: client interpretation only

| Response | Local interpretation | Action |
|---|---|---|
| 402 QUOTA_EXCEEDED with reason FOLIO_LIMIT_EXCEEDED / TRANSLATION_LIMIT_EXCEEDED / MONTHLY_QUOTA_EXCEEDED | Exact monthly limit | Manual Retry after known deadline (including exact/elapsed valid reset), otherwise none |
| 429 RATE_LIMITED with DAILY_QUOTA_EXCEEDED | Daily AI limit | Manual Retry after known deadline |
| 429 RATE_LIMIT_EXCEEDED or ordinary pacing | Temporary rate limit | Manual Retry after cooldown if known |
| 402 TIER_REQUIRED with valid paid required_tier and no contradictory current tier | Capability requires plan | Existing View Plans for valid tier |
| 402 opaque, malformed or contradictory | Request declined | No plan inference or alternate request |
| 401 / missing auth | Sign in again or sign in | Existing auth presentation |
| 403 | Request declined | No tier inference |
| 503 MEMBERSHIP_UNAVAILABLE body/header | Membership check unavailable | Manual Retry only |
| genuine temporary transport/5xx | Existing degraded behavior | Retry when online; preserve valid normal Folio fallback |
| offline / cancellation | Offline or silent cancellation | No network action until a true observed offline→online transition; then manual recovery |
 
`required_tier` on QUOTA_EXCEEDED is a recommendation, not a TIER_REQUIRED; trial is not a paid-tier assertion. Ignore raw diagnostic copy. Preserve existing JSON and non-AI ReaderPodAPIError ABI, response caching, original article and HN comments. Only strict AI opt-in status handling; no TTS or normal translation policy change.
