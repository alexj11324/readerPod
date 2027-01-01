# Reader AI admission error continuity (#1099)

**Status:** scoped by independent reviewer; implementation and acceptance pending.
**Baseline:** `cabc6e34`. Follow-up to #1069; no server contract change.

## User stories and acceptance

1. Given a Folio question or inline summary, or an HN digest or bilingual comment request, when the server returns a real monthly Folio or translation limit, monthly or daily AI allowance cap, or burst pacing, the reader sees the short reason in her interface language and a real retry time only if supplied. A paid customer who has exhausted an allowance is not told to buy membership. No retry/alternate Folio thread is automatically created after an admission denial. A known future retry deadline suppresses manual Retry until it passes; missing/opaque allowance data does not imply a reset.
2. Given HTTP 401, explicit validated paid tier requirement, membership-verification refusal, opaque 402, or 403, the UI distinguishes sign-in, View Plans (only the validated tier), temporary membership verification and generic decline. No Retry for a permanent/uncertain admission denial; a transient service failure may be retried. Offline errors never offer a nonfunctional network action.
3. Given an HN translation batch succeeded before a later denial, earlier translations, original comments, and cache remain accessible. Retrying only missing data after a confirmed reset or intentional recoverable error never discards prior data. Folio existing history and streamed content remain intact. Responses must not be shared across article, language, or account contexts.
4. Given a normal generation, cancellation, or genuine service outage, the existing streaming, article summary, and HN flows still operate; no change to the original text, saved body identity, auth infrastructure, provider, plan, backend or non-AI API contract.
5. All error copy/actions are concise and localized for en/es/fr/ja/ko/zh-Hans/zh-Hant. Actual iPhone/iPad views expose readable accessible messages, correct action and no unnecessary controls in failure and normal states.

## Success criteria
SC-1 wire regression fixtures show exact structured reasons, malformed data fail-closed, and one request on definitive denials / zero alternate calls.
SC-2 seven locale catalog parity, existing valid plan/sign-in destinations, truthful reset timing.
SC-3 affected app/Core/transport tests and D6/Apple gates, actual authorized iPhone/iPad responsive screenshots and independent exact binary PASS before coordinator PR.
