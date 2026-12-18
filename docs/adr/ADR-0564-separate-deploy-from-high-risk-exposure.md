# ADR-0564: Separate deploy from exposure for high-risk changes

- **Status**: Accepted release policy; rollout adoption and evidence tracked separately
- **Related issue**: [#564](https://github.com/alexj11324/readerPod/issues/564)
- **Decision branch**: `docs/564-vercel-release-pattern`

## Decision

Keep the existing protected automatic deployment on `main`. Ordinary changes publish immediately after the existing CI. For a high-risk user-facing feature (for example, a change to subscription entitlement decisions), follow [Vercel's published feature-flag workflow](https://vercel.com/blog/vercel-flags-platform-native-feature-flags): deploy the code, leave new behavior off for normal users, enable it for internal accounts, check the affected behavior, and release it to everyone once it works. If it regresses, disable the new behavior without another deployment. Flag evaluation uses the verified account and never grants membership by itself. Reuse PostHog for a single server-side exposure decision on the verified account; do not add a second provider or a second policy path. RevenueCat remains authoritative for ReaderPod subscription entitlements. The current global membership deployment variable and iOS-only flag evaluation are not proof of server-side targeting. Retire a rollout flag when it is no longer needed.

This is not a mandatory canary for every deployment. Internal verification of a flagged feature does not gate merge or automatic backend deploy. It gates enabling that feature for everyone. This decision does not authorize switching off the current production membership authority as a drill.

## Verification and recovery

The existing Synthetic Canary checks `/health` and signed-out rejection. Reuse it for those checks; use existing telemetry and an authenticated end-to-end check for the changed feature. Do not treat the signed-out probes as evidence of paid playback. For subscription and TTS, the smallest useful check is that an eligible Pro account gets the Pro decision, an ordinary account does not, and a provider failure is not reported as a successful playback. Keep sandbox purchases out of production entitlement results, and do not create a charge for a release check. Log the deployed version and the observed outcome without recording credentials or customer identifiers.

If a code release requires rollback, use the existing authorized recovery path and verify both the Worker version and the Django image plus the affected request. [Cloudflare's Container rollout docs](https://developers.cloudflare.com/containers/configuration/rollouts/) explain that the Worker can become active before the Container update and that the two operations are not transactional. A Worker rollback alone therefore does not prove the pair was restored. Recover database changes separately through the existing migration process.

Do not add a normal-release approval, another workflow, a receipt-before-merge rule, or duplicate CI. Deployment, feature exposure, and successful business verification are separate facts. See also [Vercel's Instant Rollback](https://vercel.com/docs/instant-rollback).
