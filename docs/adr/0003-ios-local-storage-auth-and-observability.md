# ADR 0003: iOS Local Persistence (GRDB.swift), Auth (Clerk), Monetization (RevenueCat) & Full-Stack Observability (PostHog)

- **Status**: Accepted
- **Date**: 2026-12-07
- **Deciders**: ReaderPod Product & Engineering
- **Supersedes**: Open candidate notes in Constitution v1.1.0 & `001` research for local persistence, auth, and observability

## Context

ReaderPod requires:
1. Offline-first local storage on iOS & iPadOS with fast full-text search (FTS5), reliable Share Extension App Group multi-process access, and zero EOL vendor risk.
2. Frictionless Apple + Google + Email OTP authentication across native iOS/iPadOS and the Python/Django API without maintaining a separate custom OAuth/token service.
3. Reliable StoreKit 2 subscription entitlement syncing without hand-building receipt validation and renewal webhook infrastructure.
4. Unified product analytics and crash/exception monitoring across iOS Swift and Python/Django without operating redundant observability SaaS vendors.

## Decision

1. **Local Persistence — `GRDB.swift` (SQLite + FTS5)**:
   - Use **`GRDB.swift`** over SQLite with WAL mode and FTS5 full-text indexing stored in the shared App Group container so the main app and Share Extension read/write safely offline.
   - **Rejected**: Realm Swift (MongoDB Atlas Device Sync reached EOL in 2025; ecosystem declining) and SwiftData (immature FTS5 and App Group multi-process ergonomics for complex offline sync).
2. **Authentication — Clerk (Auth SaaS)**:
   - Use **Clerk** (`clerk-ios` Swift SDK) for Sign in with Apple, Google Sign-In, and Email OTP.
   - The Django backend verifies Clerk-issued JWTs via JWKS and maps `clerk_user_id` to local `User` records in PlanetScale Postgres.
   - **Rejected**: Better Auth (TypeScript/Node runtime mismatch with Python/Django), Auth0 (B2B-oriented pricing), custom OAuth/OTP token stack (unnecessary P0 boilerplate).
3. **Monetization — RevenueCat (StoreKit 2)**:
   - Use **RevenueCat** iOS SDK + webhook sync to PlanetScale Postgres for server-side entitlement enforcement.
4. **Analytics & Crash/Error Tracking — PostHog (Single Vendor)**:
   - Use **PostHog** across both iOS (`PostHogSDK` with `errorTrackingConfig.autoCapture = true` + CI dSYM upload) and Django (`posthog.contrib.django.middleware.PostHogMiddleware`) for product events, session replay, and crash/exception tracking.
   - **Rejected**: Adding Sentry as a separate vendor at P0 (PostHog Error Tracking covers both iOS crashes and Django exceptions).

## Consequences

- **Positive**: Zero EOL storage risk; rock-solid offline FTS5 & Share Extension reliability; fastest path to Apple/Google/Email auth (free up to 10k MAU on Clerk) and StoreKit 2 subscriptions; single observability vendor (PostHog).
- **Trade-offs**: Clerk introduces an external auth dependency (mitigated by keeping all domain user relations keyed on internal UUID + `clerk_user_id` so auth provider migration remains bounded).
- **Verification**: Validate App Group WAL concurrency between Share Extension and main app, Clerk JWT verification in Django, and PostHog dSYM symbolication in `001` local verification.
